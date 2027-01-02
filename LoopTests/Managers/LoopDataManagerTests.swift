//
//  LoopDataManagerTests.swift
//  LoopTests
//
//  Created by Anna Quinlan on 8/4/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopAlgorithm
import LoopKit

@testable import LoopCore
@testable import Loop

public typealias JSONDictionary = [String: Any]

extension TimeZone {
    static var fixtureTimeZone: TimeZone {
        return TimeZone(secondsFromGMT: 25200)!
    }
    
    static var utcTimeZone: TimeZone {
        return TimeZone(secondsFromGMT: 0)!
    }
}

extension ISO8601DateFormatter {
    static func localTimeDate(timeZone: TimeZone = .fixtureTimeZone) -> Self {
        let formatter = self.init()

        formatter.formatOptions = .withInternetDateTime
        formatter.formatOptions.subtract(.withTimeZone)
        formatter.timeZone = timeZone

        return formatter
    }
}

@MainActor
class LoopDataManagerTests: XCTestCase {
    
    class MockAlertIssuer: AlertIssuer {
        func issueAlert(_ alert: LoopKit.Alert) {
        }

        func retractAlert(identifier: LoopKit.Alert.Identifier) {
        }
    }
    
    // MARK: Constants for testing
    let retrospectiveCorrectionEffectDuration = TimeInterval(hours: 1)
    let retrospectiveCorrectionGroupingInterval = 1.01
    let retrospectiveCorrectionGroupingIntervalMultiplier = 1.01
    let inputDataRecencyInterval = TimeInterval(minutes: 15)
    let dateFormatter = ISO8601DateFormatter.localTimeDate()
    let defaultAccuracy = 1.0 / 40.0
    
    var suspendThreshold: GlucoseThreshold {
        return GlucoseThreshold(unit: .milligramsPerDeciliter, value: 75)
    }
    
    var adultExponentialInsulinModel: InsulinModel = ExponentialInsulinModel(actionDuration: 21600.0, peakActivityTime: 4500.0)

    var glucoseTargetRangeSchedule: GlucoseRangeSchedule {
        return GlucoseRangeSchedule(unit: .milligramsPerDeciliter, dailyItems: [
            RepeatingScheduleValue(startTime: TimeInterval(0), value: DoubleRange(minValue: 100, maxValue: 110)),
            RepeatingScheduleValue(startTime: TimeInterval(28800), value: DoubleRange(minValue: 90, maxValue: 100)),
            RepeatingScheduleValue(startTime: TimeInterval(75600), value: DoubleRange(minValue: 100, maxValue: 110))
        ], timeZone: .utcTimeZone)!
    }
    
    // MARK: Stores
    let persistenceController = PersistenceController.mock()
    var doseStore = MockDoseStore()
    var glucoseStore = MockGlucoseStore()
    var carbStore = MockCarbStore()
    var dosingDecisionStore: MockDosingDecisionStore!
    var loopDataManager: LoopDataManager!
    var deliveryDelegate: MockDeliveryDelegate!
    var settingsProvider: MockSettingsProvider!
    var temporaryPresetsManager: TemporaryPresetsManager!

    private var now: Date { TestingDate.currentTestingDate() }

    func d(_ interval: TimeInterval) -> Date {
        TestingDate.currentTestingDate().addingTimeInterval(interval)
    }

    override func setUp() async throws {
        let basalRateSchedule = loadBasalRateScheduleFixture("basal_profile")
        let insulinSensitivitySchedule = InsulinSensitivitySchedule(
            unit: .milligramsPerDeciliter,
            dailyItems: [
                RepeatingScheduleValue(startTime: 0, value: 45),
                RepeatingScheduleValue(startTime: 32400, value: 55)
            ],
            timeZone: .utcTimeZone
        )!
        let carbRatioSchedule = CarbRatioSchedule(
            unit: .gram,
            dailyItems: [
                RepeatingScheduleValue(startTime: 0.0, value: 10.0),
            ],
            timeZone: .utcTimeZone
        )!

        let settings = StoredSettings(
            dosingEnabled: true,
            glucoseTargetRangeSchedule: glucoseTargetRangeSchedule,
            maximumBasalRatePerHour: 6,
            maximumBolus: 5,
            suspendThreshold: suspendThreshold,
            basalRateSchedule: basalRateSchedule,
            insulinSensitivitySchedule: insulinSensitivitySchedule,
            carbRatioSchedule: carbRatioSchedule,
            automaticDosingStrategy: .automaticBolus
        )

        settingsProvider = MockSettingsProvider(settings: settings)

        TestingDate.setFixedTestingDate(dateFormatter.date(from: "2023-07-29T19:21:00Z")!)

        doseStore.lastAddedPumpData = now

        dosingDecisionStore = MockDosingDecisionStore()

        temporaryPresetsManager = TemporaryPresetsManager(settingsProvider: settingsProvider, presetHistory: TemporaryScheduleOverrideHistory())

        loopDataManager = LoopDataManager(
            lastLoopCompleted: now,
            temporaryPresetsManager: temporaryPresetsManager,
            settingsProvider: settingsProvider,
            doseStore: doseStore,
            glucoseStore: glucoseStore,
            carbStore: carbStore,
            crashRecoveryManager: CrashRecoveryManager(alertIssuer: MockAlertIssuer()),
            dosingDecisionStore: dosingDecisionStore,
            trustedTimeOffset: { 0 },
            analyticsServicesManager: nil,
            carbAbsorptionModel: .piecewiseLinear
        )

        deliveryDelegate = MockDeliveryDelegate()
        loopDataManager.deliveryDelegate = deliveryDelegate

        deliveryDelegate.basalDeliveryState = .active(now.addingTimeInterval(-.hours(2)))
    }

    override func tearDownWithError() throws {
        dosingDecisionStore.storeExpectation = nil
        loopDataManager = nil
    }

    // MARK: Functions to load fixtures
    func loadLocalDateGlucoseEffect(_ name: String) -> [GlucoseEffect] {
        let fixture: [JSONDictionary] = loadFixture(name)
        let localDateFormatter = ISO8601DateFormatter.localTimeDate()

        return fixture.map {
            return GlucoseEffect(startDate: localDateFormatter.date(from: $0["date"] as! String)!, quantity: LoopQuantity(unit: LoopUnit(from: $0["unit"] as! String), doubleValue:$0["amount"] as! Double))
        }
    }

    func loadPredictedGlucoseFixture(_ name: String) -> [PredictedGlucoseValue] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let url = bundle.url(forResource: name, withExtension: "json")!
        return try! decoder.decode([PredictedGlucoseValue].self, from: try! Data(contentsOf: url))
    }

    // MARK: Tests
    func testForecastFromLiveCaptureInputData() async {

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let url = bundle.url(forResource: "live_capture_input", withExtension: "json")!
        let predictionInput = try! decoder.decode(LoopPredictionInput.self, from: try! Data(contentsOf: url))

        // Therapy settings in the "live capture" input only have one value, so we can fake some schedules
        // from the first entry of each therapy setting's history.
        let basalRateSchedule = BasalRateSchedule(dailyItems: [
            RepeatingScheduleValue(startTime: 0, value: predictionInput.basal.first!.value)
        ])
        let insulinSensitivitySchedule = InsulinSensitivitySchedule(
            unit: .milligramsPerDeciliter,
            dailyItems: [
                RepeatingScheduleValue(startTime: 0, value: predictionInput.sensitivityMgdlPerUnit.first!.value)
            ],
            timeZone: .utcTimeZone
        )!
        let carbRatioSchedule = CarbRatioSchedule(
            unit: .gram,
            dailyItems: [
                RepeatingScheduleValue(startTime: 0.0, value: predictionInput.carbRatio.first!.value)
            ],
            timeZone: .utcTimeZone
        )!

        settingsProvider.settings = StoredSettings(
            dosingEnabled: true,
            glucoseTargetRangeSchedule: glucoseTargetRangeSchedule,
            maximumBasalRatePerHour: 10,
            maximumBolus: 5,
            suspendThreshold: GlucoseThreshold(unit: .milligramsPerDeciliter, value: 65),
            basalRateSchedule: basalRateSchedule,
            insulinSensitivitySchedule: insulinSensitivitySchedule,
            carbRatioSchedule: carbRatioSchedule,
            automaticDosingStrategy: .automaticBolus
        )

        glucoseStore.storedGlucose = predictionInput.glucoseHistory.map { StoredGlucoseSample.from(fixture: $0) }

        let currentDate = glucoseStore.latestGlucose!.startDate
        TestingDate.setFixedTestingDate(currentDate)

        doseStore.doseHistory = predictionInput.doses.map { DoseEntry.from(fixture: $0) }
        doseStore.lastAddedPumpData = predictionInput.doses.last!.startDate
        carbStore.carbHistory = predictionInput.carbEntries.map { StoredCarbEntry.from(fixture: $0) }

        let expectedPredictedGlucose = loadPredictedGlucoseFixture("live_capture_predicted_glucose")

        await loopDataManager.updateDisplayState()

        let predictedGlucose = loopDataManager.displayState.output?.predictedGlucose

        XCTAssertNotNil(predictedGlucose)

        XCTAssertEqual(expectedPredictedGlucose.count, predictedGlucose!.count)

        for (expected, calculated) in zip(expectedPredictedGlucose, predictedGlucose!) {
            XCTAssertEqual(expected.startDate, calculated.startDate)
            XCTAssertEqual(expected.quantity.doubleValue(for: .milligramsPerDeciliter), calculated.mgdl, accuracy: defaultAccuracy)
        }

        await loopDataManager.loop()

        XCTAssertEqual(0, deliveryDelegate.lastEnact.bolus)
        XCTAssertEqual(0, deliveryDelegate.lastEnact.tempBasal?.unitsPerHour)
    }


    func testDisplayUpdatesRequestedTogetherShareRuns() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 120)),
        ]
        await loopDataManager.updateDisplayState()
        let fetchesPerUpdate = glucoseStore.getGlucoseSamplesCallCount
        glucoseStore.getGlucoseSamplesCallCount = 0

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask { await self.loopDataManager.updateDisplayState() }
            }
        }

        XCTAssertGreaterThan(fetchesPerUpdate, 0)
        XCTAssertLessThanOrEqual(glucoseStore.getGlucoseSamplesCallCount, 2 * fetchesPerUpdate)
        XCTAssertEqual(120, loopDataManager.eventualBG)
    }

    func testDisplayUpdateRequestedDuringAnUpdateSeesNewData() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 120)),
        ]
        let first = Task { await self.loopDataManager.updateDisplayState() }
        await Task.yield()
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 150)),
        ]
        await loopDataManager.updateDisplayState()
        await first.value

        XCTAssertEqual(150, loopDataManager.eventualBG)
    }

    func testHighAndStable() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 120)),
        ]

        await loopDataManager.updateDisplayState()

        XCTAssertEqual(120, loopDataManager.eventualBG)
        XCTAssert(loopDataManager.displayState.output!.effects.momentum.isEmpty)

        await loopDataManager.loop()

        XCTAssertEqual(0.2, deliveryDelegate.lastEnact.bolus!, accuracy: defaultAccuracy)
    }

    private func mmol(_ mgdl: Double) -> Double {
        LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: mgdl).doubleValue(for: .millimolesPerLiter)
    }

    /// The setUp therapy settings, expressed in mmol/L
    private func useMmolSettings() {
        settingsProvider.settings.insulinSensitivitySchedule = InsulinSensitivitySchedule(
            unit: .millimolesPerLiter,
            dailyItems: [
                RepeatingScheduleValue(startTime: 0, value: mmol(45)),
                RepeatingScheduleValue(startTime: 32400, value: mmol(55))
            ],
            timeZone: .utcTimeZone
        )!
        settingsProvider.settings.glucoseTargetRangeSchedule = GlucoseRangeSchedule(unit: .millimolesPerLiter, dailyItems: [
            RepeatingScheduleValue(startTime: TimeInterval(0), value: DoubleRange(minValue: mmol(100), maxValue: mmol(110))),
            RepeatingScheduleValue(startTime: TimeInterval(28800), value: DoubleRange(minValue: mmol(90), maxValue: mmol(100))),
            RepeatingScheduleValue(startTime: TimeInterval(75600), value: DoubleRange(minValue: mmol(100), maxValue: mmol(110)))
        ], timeZone: .utcTimeZone)!
        settingsProvider.settings.suspendThreshold = GlucoseThreshold(unit: .millimolesPerLiter, value: mmol(75))
    }

    func testMmolSettingsDoseTheSameAsMgdl() async throws {
        useMmolSettings()
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: LoopQuantity(unit: .millimolesPerLiter, doubleValue: mmol(120))),
        ]

        let input = try await loopDataManager.fetchData(for: now)
        let sensitivityNow = input.sensitivityMgdlPerUnit.first { $0.startDate <= now && $0.endDate > now }!.value
        let targetNow = input.targetMgdl.first { $0.startDate <= now && $0.endDate > now }!.value
        XCTAssertEqual(sensitivityNow, 55, accuracy: 1e-9)
        XCTAssertEqual(targetNow.lowerBound, 90, accuracy: 1e-9)
        XCTAssertEqual(targetNow.upperBound, 100, accuracy: 1e-9)
        XCTAssertEqual(input.suspendThresholdMgdl!, 75, accuracy: 1e-9)

        await loopDataManager.updateDisplayState()
        XCTAssertEqual(120, loopDataManager.eventualBG!, accuracy: 1e-9)

        await loopDataManager.loop()
        XCTAssertEqual(0.2, deliveryDelegate.lastEnact.bolus!, accuracy: defaultAccuracy)
    }

    func testMmolSettingsRecommendTheSameManualBolusAsMgdl() async throws {
        let values: [Double] = [100, 130, 160, 190]
        func history(_ unit: LoopUnit) -> [StoredGlucoseSample] {
            values.enumerated().map { index, mgdl in
                let value = unit == .milligramsPerDeciliter ? mgdl : mmol(mgdl)
                return StoredGlucoseSample(startDate: d(.minutes(Double(5 * index - 18))), quantity: LoopQuantity(unit: unit, doubleValue: value))
            }
        }
        let carbs = CarbEntryChange.add(NewCarbEntry(syncIdentifier: "mmol-test", quantity: .carbs(value: 30), startDate: d(.minutes(-1)), foodType: nil, absorptionTime: .hours(3)))

        glucoseStore.storedGlucose = history(.milligramsPerDeciliter)
        let mgdlRecommendation = try await loopDataManager.recommendManualBolus(carbEntryChange: carbs)!
        let mgdlPreview = try await loopDataManager.generatePrediction(carbEntryChange: carbs, potentialDose: nil, manualGlucose: nil).predictedGlucose

        useMmolSettings()
        glucoseStore.storedGlucose = history(.millimolesPerLiter)
        let mmolRecommendation = try await loopDataManager.recommendManualBolus(carbEntryChange: carbs)!
        let mmolPreview = try await loopDataManager.generatePrediction(carbEntryChange: carbs, potentialDose: nil, manualGlucose: nil).predictedGlucose

        XCTAssertGreaterThan(mgdlRecommendation.amount, 0)
        XCTAssertEqual(mmolRecommendation.amount, mgdlRecommendation.amount, accuracy: 1e-9)
        XCTAssertEqual(mmolRecommendation.notice == nil, mgdlRecommendation.notice == nil)
        XCTAssertEqual(mmolPreview.count, mgdlPreview.count)
        for (mmolValue, mgdlValue) in zip(mmolPreview, mgdlPreview) {
            XCTAssertEqual(mmolValue.startDate, mgdlValue.startDate)
            XCTAssertEqual(mmolValue.quantity.doubleValue(for: .milligramsPerDeciliter), mgdlValue.quantity.doubleValue(for: .milligramsPerDeciliter), accuracy: 1e-9)
        }
    }

    func testLoopCoreConstantsMatchTheAlgorithm() {
        XCTAssertEqual(LoopCoreConstants.inputDataRecencyInterval, Algorithm.inputDataRecencyInterval)
        XCTAssertEqual(LoopCoreConstants.maximumCarbAbsorptionTimeInterval, LoopAlgorithm.CarbMath.maximumAbsorptionTimeInterval)
    }

    func testHighAndFalling() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-18)), quantity: .glucose(value: 200)),
            StoredGlucoseSample(startDate: d(.minutes(-13)), quantity: .glucose(value: 190)),
            StoredGlucoseSample(startDate: d(.minutes(-8)), quantity: .glucose(value: 180)),
            StoredGlucoseSample(startDate: d(.minutes(-3)), quantity: .glucose(value: 170)),
        ]

        await loopDataManager.updateDisplayState()

        XCTAssertEqual(129.3, loopDataManager.eventualBG!, accuracy: 0.5)
        XCTAssert(!loopDataManager.displayState.output!.effects.momentum.isEmpty)

        await loopDataManager.loop()

        // Should correct high.
        XCTAssertEqual(0.25, deliveryDelegate.lastEnact.bolus!, accuracy: defaultAccuracy)
    }

    func testHighAndRisingWithCOB() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-18)), quantity: .glucose(value: 200)),
            StoredGlucoseSample(startDate: d(.minutes(-13)), quantity: .glucose(value: 210)),
            StoredGlucoseSample(startDate: d(.minutes(-8)), quantity: .glucose(value: 220)),
            StoredGlucoseSample(startDate: d(.minutes(-3)), quantity: .glucose(value: 230)),
        ]

        await loopDataManager.updateDisplayState()

        XCTAssertEqual(270.7, loopDataManager.eventualBG!, accuracy: 0.5)
        XCTAssert(!loopDataManager.displayState.output!.effects.momentum.isEmpty)

        await loopDataManager.loop()

        // Should correct high.
        XCTAssertEqual(1.3, deliveryDelegate.lastEnact.bolus!, accuracy: defaultAccuracy)
    }

    func testLowAndFalling() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-18)), quantity: .glucose(value: 100)),
            StoredGlucoseSample(startDate: d(.minutes(-13)), quantity: .glucose(value: 95)),
            StoredGlucoseSample(startDate: d(.minutes(-8)), quantity: .glucose(value: 90)),
            StoredGlucoseSample(startDate: d(.minutes(-3)), quantity: .glucose(value: 85)),
        ]

        await loopDataManager.updateDisplayState()

        XCTAssertEqual(64.6, loopDataManager.eventualBG!, accuracy: 0.5)
        XCTAssert(!loopDataManager.displayState.output!.effects.momentum.isEmpty)

        await loopDataManager.loop()

        // Should not bolus, and should low temp.
        XCTAssertEqual(0, deliveryDelegate.lastEnact.bolus!, accuracy: defaultAccuracy)
        XCTAssertEqual(0, deliveryDelegate.lastEnact.tempBasal!.unitsPerHour, accuracy: defaultAccuracy)
    }


    func testLowAndFallingWithCOB() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-18)), quantity: .glucose(value: 100)),
            StoredGlucoseSample(startDate: d(.minutes(-13)), quantity: .glucose(value: 95)),
            StoredGlucoseSample(startDate: d(.minutes(-8)), quantity: .glucose(value: 92)),
            StoredGlucoseSample(startDate: d(.minutes(-3)), quantity: .glucose(value: 90)),
        ]

        carbStore.carbHistory = [
            StoredCarbEntry(startDate: d(.minutes(-5)), quantity: .carbs(value: 20))
        ]

        await loopDataManager.updateDisplayState()

        XCTAssertEqual(191.4, loopDataManager.eventualBG!, accuracy: 0.5)
        XCTAssert(!loopDataManager.displayState.output!.effects.momentum.isEmpty)

        await loopDataManager.loop()

        // Because eventual is high, but mid-term is low, stay neutral in delivery.
        XCTAssertEqual(0, deliveryDelegate.lastEnact.bolus!, accuracy: defaultAccuracy)
    }

    func testOpenLoopCancelsTempBasal() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 150)),
        ]

        let dose = DoseEntry(type: .tempBasal, startDate: Date(), value: 1.0, unit: .unitsPerHour, doseId: nil)
        deliveryDelegate.basalDeliveryState = .tempBasal(dose)

        dosingDecisionStore.storeExpectation = expectation(description: #function)
        // DIY: loop decision + post-dose remote-recommendation decision. Wait for
        // both so the second (async) store can't leak into a later test.
        dosingDecisionStore.storeExpectation!.expectedFulfillmentCount = 2
        settingsProvider.dosingEnabled = false

        await fulfillment(of: [dosingDecisionStore.storeExpectation!], timeout: 10)

        let expectedAutomaticDoseRecommendation = AutomaticDoseRecommendation(basalAdjustment: .cancel, direction: .decrease)
        XCTAssertEqual(deliveryDelegate.lastEnact.bolus, expectedAutomaticDoseRecommendation.bolusUnits)
        XCTAssertEqual(deliveryDelegate.lastEnact.tempBasal, expectedAutomaticDoseRecommendation.basalAdjustment)
        XCTAssertEqual(dosingDecisionStore.dosingDecisions.count, 2)
        XCTAssertEqual(dosingDecisionStore.dosingDecisions[0].reason, "automaticDosingDisabled")
        XCTAssertEqual(dosingDecisionStore.dosingDecisions[0].automaticDoseRecommendation, expectedAutomaticDoseRecommendation)
    }

    func testLoopEnactsTempBasalWithoutManualBolusRecommendation() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 150)),
        ]

        settingsProvider.settings.automaticDosingStrategy = .tempBasalOnly

        await loopDataManager.loop()

        let expectedAutomaticDoseRecommendation = AutomaticDoseRecommendation(basalAdjustment: TempBasalRecommendation(unitsPerHour: 3.0, duration: .minutes(30)), direction: .increase)
        XCTAssertEqual(deliveryDelegate.lastEnact.bolus, expectedAutomaticDoseRecommendation.bolusUnits)
        XCTAssertEqual(deliveryDelegate.lastEnact.tempBasal, expectedAutomaticDoseRecommendation.basalAdjustment)
        XCTAssertEqual(dosingDecisionStore.dosingDecisions.count, 2)  // DIY: loop decision + post-dose remote-recommendation decision
        if dosingDecisionStore.dosingDecisions.count == 2 {
            XCTAssertEqual(dosingDecisionStore.dosingDecisions[0].reason, "loop")
            XCTAssertEqual(dosingDecisionStore.dosingDecisions[0].automaticDoseRecommendation, expectedAutomaticDoseRecommendation)
            XCTAssertNil(dosingDecisionStore.dosingDecisions[0].manualBolusRecommendation)
            XCTAssertNil(dosingDecisionStore.dosingDecisions[0].manualBolusRequested)
        }
    }

    private func staleRisingCGMHistory() -> [StoredGlucoseSample] {
        [
            StoredGlucoseSample(startDate: d(.minutes(-30)), quantity: .glucose(value: 110)),
            StoredGlucoseSample(startDate: d(.minutes(-25)), quantity: .glucose(value: 125)),
            StoredGlucoseSample(startDate: d(.minutes(-20)), quantity: .glucose(value: 140)),
        ]
    }

    func testLoopWithOnlyStaleCGMDataDoesNotDose() async {
        glucoseStore.storedGlucose = staleRisingCGMHistory()
        settingsProvider.settings.automaticDosingStrategy = .tempBasalOnly

        await loopDataManager.loop()

        XCTAssertNil(deliveryDelegate.lastEnact.tempBasal)
        XCTAssertEqual(dosingDecisionStore.dosingDecisions.first?.errors.first?.id, "glucoseTooOld")
    }

    func testLoopDosesOnAManualGlucoseWithoutTheStaleCGMTrend() async {
        glucoseStore.storedGlucose = staleRisingCGMHistory() + [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 150), wasUserEntered: true),
        ]
        settingsProvider.settings.automaticDosingStrategy = .tempBasalOnly

        await loopDataManager.loop()

        // The same temp basal as a lone 150 mg/dL reading: no momentum or RC from the CGM trend.
        XCTAssertEqual(deliveryDelegate.lastEnact.tempBasal, TempBasalRecommendation(unitsPerHour: 3.0, duration: .minutes(30)))
        XCTAssertEqual(dosingDecisionStore.dosingDecisions.first?.reason, "loop")
        XCTAssertEqual(dosingDecisionStore.dosingDecisions.first?.errors, [])
        XCTAssertEqual(loopDataManager.displayState.output?.effects.momentum, [])
        XCTAssertEqual(loopDataManager.displayState.output?.effects.totalRetrospectiveCorrectionEffect ?? 0, 0)
    }

    func testSecondManualGlucoseSoonAfterDoesNotRepeatTheCorrection() async throws {
        settingsProvider.settings.automaticDosingStrategy = .automaticBolus
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-6)), quantity: .glucose(value: 250), wasUserEntered: true),
        ]

        let recommendation = try await loopDataManager.recommendManualBolus()
        let fullCorrection = try XCTUnwrap(recommendation).amount

        await loopDataManager.loop()
        let firstBolus = try XCTUnwrap(deliveryDelegate.lastEnact.bolus)
        XCTAssertGreaterThan(firstBolus, 0)

        doseStore.doseHistory = [
            DoseEntry(type: .bolus, startDate: d(.minutes(-5)), endDate: d(.minutes(-4)), value: firstBolus, unit: .units, deliveredUnits: firstBolus)
        ]
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-6)), quantity: .glucose(value: 250), wasUserEntered: true),
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 250), wasUserEntered: true),
        ]
        deliveryDelegate.lastEnact = (nil, nil)

        await loopDataManager.loop()

        let secondBolus = deliveryDelegate.lastEnact.bolus ?? 0
        XCTAssertLessThan(secondBolus, firstBolus)
        XCTAssertLessThanOrEqual(firstBolus + secondBolus, fullCorrection)
    }

    func testLoopAfterManualGlucoseRunsTheLoopTrigger() async {
        var triggered = 0
        loopDataManager.loopTrigger = { triggered += 1 }

        await loopDataManager.loopAfterManualGlucose()

        XCTAssertEqual(triggered, 1)
    }

    func testOngoingTempBasalIsSufficient() async {
        // LoopDataManager should trim future temp basals when running the algorithm.
        // and should not include effects from future delivery of the temp basal in its prediction.

        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-4)), quantity: .glucose(value: 100)),
        ]

        carbStore.carbHistory = [
            StoredCarbEntry(startDate: d(.minutes(-5)), quantity: .carbs(value: 20))
        ]

        // Temp basal started one minute ago, covering carbs.
        let dose = DoseEntry(
            type: .tempBasal,
            startDate:  d(.minutes(-1)),
            endDate: d(.minutes(29)),
            value: 5.05,
            unit: .unitsPerHour,
            doseId: nil,
        )
        deliveryDelegate.basalDeliveryState = .tempBasal(dose)

        doseStore.doseHistory = [ dose ]

        settingsProvider.settings.automaticDosingStrategy = .tempBasalOnly

        await loopDataManager.loop()

        // Should not adjust delivery, as existing temp basal is correct.
        let basalAdjustment = TempBasalRecommendation(unitsPerHour: 5.046818181818183, duration: .seconds(1800))
        let expectedAutomaticDoseRecommendation = AutomaticDoseRecommendation(basalAdjustment: basalAdjustment, direction: .increase)
        XCTAssertEqual(dosingDecisionStore.dosingDecisions.count, 2)  // DIY: loop decision + post-dose remote-recommendation decision
        if dosingDecisionStore.dosingDecisions.count == 2 {
            XCTAssertEqual(dosingDecisionStore.dosingDecisions[0].reason, "loop")
            XCTAssertEqual(dosingDecisionStore.dosingDecisions[0].automaticDoseRecommendation, expectedAutomaticDoseRecommendation)
            XCTAssertNil(dosingDecisionStore.dosingDecisions[0].manualBolusRecommendation)
            XCTAssertNil(dosingDecisionStore.dosingDecisions[0].manualBolusRequested)
        }
    }


    func testLoopRecommendsTempBasalWithoutEnactingIfOpenLoop() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 150)),
        ]
        settingsProvider.dosingEnabled = false
        settingsProvider.settings.automaticDosingStrategy = .tempBasalOnly

        await loopDataManager.loop()

        let expectedAutomaticDoseRecommendation = AutomaticDoseRecommendation(basalAdjustment: TempBasalRecommendation(unitsPerHour: 3.0, duration: .minutes(30)), direction: .increase)
        XCTAssertNil(deliveryDelegate.lastEnact.bolus)
        XCTAssertNil(deliveryDelegate.lastEnact.tempBasal)
        XCTAssertEqual(dosingDecisionStore.dosingDecisions.count, 2)  // DIY: loop decision + post-dose remote-recommendation decision
        XCTAssertEqual(dosingDecisionStore.dosingDecisions[0].reason, "loop")
        XCTAssertEqual(dosingDecisionStore.dosingDecisions[0].automaticDoseRecommendation, expectedAutomaticDoseRecommendation)
        XCTAssertNil(dosingDecisionStore.dosingDecisions[0].manualBolusRecommendation)
        XCTAssertNil(dosingDecisionStore.dosingDecisions[0].manualBolusRequested)
    }

    func testLoopGetStateRecommendsManualBolusWithoutMomentum() async {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-18)), quantity: .glucose(value: 100)),
            StoredGlucoseSample(startDate: d(.minutes(-13)), quantity: .glucose(value: 130)),
            StoredGlucoseSample(startDate: d(.minutes(-8)), quantity: .glucose(value: 160)),
            StoredGlucoseSample(startDate: d(.minutes(-3)), quantity: .glucose(value: 190)),
        ]

        loopDataManager.usePositiveMomentumAndRCForManualBoluses = true
        var recommendation = try! await loopDataManager.recommendManualBolus()!
        XCTAssertEqual(recommendation.amount, 3.6, accuracy: 0.01)

        loopDataManager.usePositiveMomentumAndRCForManualBoluses = false
        recommendation = try! await loopDataManager.recommendManualBolus()!
        XCTAssertEqual(recommendation.amount, 1.75, accuracy: 0.01)

    }

    func testRemoteRecommendationIsRoundedToPumpVolumes() async throws {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-18)), quantity: .glucose(value: 100)),
            StoredGlucoseSample(startDate: d(.minutes(-13)), quantity: .glucose(value: 130)),
            StoredGlucoseSample(startDate: d(.minutes(-8)), quantity: .glucose(value: 160)),
            StoredGlucoseSample(startDate: d(.minutes(-3)), quantity: .glucose(value: 190)),
        ]

        await loopDataManager.updateDisplayState()
        let unrounded = try XCTUnwrap(loopDataManager.displayState.output?.recommendation?.manual?.amount)
        let rounded = deliveryDelegate.roundBolusVolume(units: unrounded)
        XCTAssertNotEqual(unrounded, rounded)

        await loopDataManager.updateRemoteRecommendation(force: true)

        let decision = try XCTUnwrap(dosingDecisionStore.dosingDecisions.last { $0.reason == "updateRemoteRecommendation" })
        XCTAssertEqual(decision.manualBolusRecommendation?.recommendation.amount, rounded)
    }

    private func pendingCarbEntry(at date: Date) -> CarbEntryChange {
        .add(NewCarbEntry(date: now, syncIdentifier: UUID().uuidString,
                          quantity: LoopQuantity(unit: .gram, doubleValue: 20),
                          startDate: date, foodType: nil, absorptionTime: .hours(3)))
    }

    private func assertManualBolusAndPreviewSucceed(for change: CarbEntryChange) async throws {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 150))
        ]
        let recommendation = try await loopDataManager.recommendManualBolus(carbEntryChange: change)
        XCTAssertNotNil(recommendation)
        let preview = try await loopDataManager.generatePrediction(
            carbEntryChange: change, potentialDose: nil, manualGlucose: nil)
        XCTAssertFalse(preview.predictedGlucose.isEmpty)
    }

    func testPendingCarbEntryRemainsCoveredAfterBolusScreenAges() async throws {
        let openedAt = now
        let change = pendingCarbEntry(at: d(.hours(-12)))
        try await assertManualBolusAndPreviewSucceed(for: change)

        // The same pending entry survives a five-minute refresh. It is now older than
        // the normal 12-hour-and-one-minute query window in fetchData.
        TestingDate.setFixedTestingDate(openedAt.addingTimeInterval(.minutes(5)))
        try await assertManualBolusAndPreviewSucceed(for: change)
    }

    func testEditedCarbEntryOutsideNormalWindowIsCovered() async throws {
        let original = StoredCarbEntry(startDate: d(.hours(-13)),
                                      quantity: LoopQuantity(unit: .gram, doubleValue: 30),
                                      absorptionTime: .hours(3))
        carbStore.carbHistory = [original]
        let update = CarbEntryUpdate(date: now, quantity: LoopQuantity(unit: .gram, doubleValue: 20),
                                     startDate: original.startDate, foodType: nil, absorptionTime: .hours(3))
        try await assertManualBolusAndPreviewSucceed(for: .edit(original, update))
    }

    func testExtendedCarbScheduleCoverageIncludesHistoricalOverride() async throws {
        let entryDate = d(.hours(-13))
        let override = TemporaryScheduleOverride(
            context: .custom,
            settings: TemporaryPresetSettings(targetRange: nil, insulinNeedsScaleFactor: 2),
            startDate: entryDate,
            duration: .finite(.minutes(30)),
            enactTrigger: .local,
            syncIdentifier: UUID())
        temporaryPresetsManager.presetHistory.recordOverride(override)

        let input = try await loopDataManager.fetchData(for: now, ensureCarbCoverageStart: entryDate)
        let ratio = try XCTUnwrap(input.carbRatio.closestPrior(to: entryDate))
        let sensitivity = try XCTUnwrap(input.sensitivityMgdlPerUnit.closestPrior(to: entryDate))
        XCTAssertEqual(ratio.value, settingsProvider.settings.carbRatioSchedule!.value(at: entryDate) / 2)
        XCTAssertEqual(sensitivity.value,
                       settingsProvider.settings.insulinSensitivitySchedule!.value(at: entryDate) / 2)
    }

    func testRecentPendingCarbDoesNotShortenNormalScheduleHistory() async throws {
        let normal = try await loopDataManager.fetchData(for: now)
        let recent = try await loopDataManager.fetchData(for: now, ensureCarbCoverageStart: d(.minutes(-5)))
        XCTAssertEqual(normal.carbRatio, recent.carbRatio)
        XCTAssertEqual(normal.sensitivityMgdlPerUnit, recent.sensitivityMgdlPerUnit)
    }

    func testSlowRetrospectiveCorrectionReadsThreeDaysOfHistory() async throws {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.hours(-71)), quantity: .glucose(value: 120)),
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 150))
        ]
        carbStore.carbHistory = [
            StoredCarbEntry(startDate: d(.hours(-80)), quantity: .carbs(value: 20))
        ]

        let normal = try await loopDataManager.fetchData(for: now)
        XCTAssertEqual(normal.glucoseHistory.count, 1)
        XCTAssertTrue(normal.carbEntries.isEmpty)
        XCTAssertFalse(normal.experiments.contains(.slowRetrospectiveCorrection))

        UserDefaults.standard.slowRetrospectiveCorrectionEnabled = true
        defer { UserDefaults.standard.slowRetrospectiveCorrectionEnabled = false }

        let slow = try await loopDataManager.fetchData(for: now)
        XCTAssertEqual(slow.glucoseHistory.count, 2)
        XCTAssertEqual(slow.carbEntries.count, 1)
        XCTAssertTrue(slow.experiments.contains(.slowRetrospectiveCorrection))
        // The algorithm refuses carb entries older than the carb ratio and ISF timelines.
        XCTAssertLessThanOrEqual(try XCTUnwrap(slow.carbRatio.first).startDate, d(.hours(-80)))
        XCTAssertLessThanOrEqual(try XCTUnwrap(slow.sensitivityMgdlPerUnit.first).startDate, d(.hours(-80)))
    }

    func testSlowRetrospectiveCorrectionIsRecordedOnTheDosingDecision() async throws {
        // Three days of a slow rise that no carbs or insulin explain
        glucoseStore.storedGlucose = stride(from: 864, through: 1, by: -1).map { step in
            StoredGlucoseSample(startDate: d(.minutes(Double(-5 * step) + 4)), quantity: .glucose(value: 250 - 0.15 * Double(step)))
        }
        UserDefaults.standard.slowRetrospectiveCorrectionEnabled = true
        defer { UserDefaults.standard.slowRetrospectiveCorrectionEnabled = false }

        await loopDataManager.loop()

        let slow = try XCTUnwrap(loopDataManager.displayState.output?.slowRetrospectiveCorrection)
        XCTAssertGreaterThan(slow.level, 0)
        XCTAssertLessThan(slow.multiplier, 1)

        let experiment = try XCTUnwrap(dosingDecisionStore.dosingDecisions.first?.algorithmExperiments?.first { $0.identifier == "slowRetrospectiveCorrection" })
        guard case .object(let parameters)? = experiment.parameters, case .number(let multiplier)? = parameters["multiplier"] else {
            return XCTFail("The multiplier is not recorded")
        }
        XCTAssertEqual(multiplier, slow.multiplier, accuracy: 0.01)
    }

    func testSlowRetrospectiveCorrectionRunsBetweenCyclesUseTheCyclesLevel() async throws {
        glucoseStore.storedGlucose = stride(from: 864, through: 1, by: -1).map { step in
            StoredGlucoseSample(startDate: d(.minutes(Double(-5 * step) + 4)), quantity: .glucose(value: 250 - 0.15 * Double(step)))
        }
        UserDefaults.standard.slowRetrospectiveCorrectionEnabled = true
        defer { UserDefaults.standard.slowRetrospectiveCorrectionEnabled = false }

        // Before any cycle, a run reads the whole window.
        await loopDataManager.updateDisplayState()
        XCTAssertEqual(loopDataManager.displayState.input?.glucoseHistory.count, 864)
        XCTAssertNil(loopDataManager.displayState.input?.slowRetrospectiveCorrectionLevel)
        let fullWindowLevel = try XCTUnwrap(loopDataManager.displayState.output?.slowRetrospectiveCorrection?.level)

        // After a cycle, runs read the usual history with the cycle's level.
        await loopDataManager.loop()
        let input = try XCTUnwrap(loopDataManager.displayState.input)
        XCTAssertLessThan(input.glucoseHistory.count, 13 * 12)
        let level = try XCTUnwrap(input.slowRetrospectiveCorrectionLevel)
        XCTAssertEqual(level, fullWindowLevel, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(loopDataManager.displayState.output?.slowRetrospectiveCorrection?.level), level)

        // An old level is not used.
        TestingDate.setFixedTestingDate(now.addingTimeInterval(.minutes(20)))
        let later = try await loopDataManager.fetchData()
        XCTAssertNil(later.slowRetrospectiveCorrectionLevel)
        XCTAssertGreaterThan(later.glucoseHistory.count, 13 * 12)
    }

    private func assertMissingCarbScheduleThrows(_ detail: ConfigurationErrorDetail, preview: Bool) async throws {
        glucoseStore.storedGlucose = [
            StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 150))
        ]
        let change = pendingCarbEntry(at: d(.hours(-13)))
        // Nonempty histories can still fail to cover the pending entry. Simulate a
        // provider that cannot supply the requested older history.
        if detail == .carbRatioSchedule {
            settingsProvider.carbRatioHistory = [
                AbsoluteScheduleValue(startDate: d(.hours(-12)), endDate: d(.hours(8)), value: 10)
            ]
        } else {
            settingsProvider.insulinSensitivityHistory = [
                AbsoluteScheduleValue(startDate: d(.hours(-12)), endDate: d(.hours(8)),
                                      value: .glucose(value: 50))
            ]
        }
        do {
            if preview {
                _ = try await loopDataManager.generatePrediction(
                    carbEntryChange: change, potentialDose: nil, manualGlucose: nil)
            } else {
                _ = try await loopDataManager.recommendManualBolus(carbEntryChange: change)
            }
            XCTFail("Expected a recoverable missing-schedule error")
        } catch LoopError.configurationError(let actual) {
            XCTAssertEqual(actual, detail)
        }
    }

    func testManualBolusRejectsMissingCarbRatioCoverage() async throws {
        try await assertMissingCarbScheduleThrows(.carbRatioSchedule, preview: false)
    }

    func testManualBolusRejectsMissingSensitivityCoverage() async throws {
        try await assertMissingCarbScheduleThrows(.insulinSensitivitySchedule, preview: false)
    }

    func testPreviewRejectsMissingCarbRatioCoverage() async throws {
        try await assertMissingCarbScheduleThrows(.carbRatioSchedule, preview: true)
    }

    func testPreviewRejectsMissingSensitivityCoverage() async throws {
        try await assertMissingCarbScheduleThrows(.insulinSensitivitySchedule, preview: true)
    }

    func testFetchDataCoversCarbEntryBeforeGlucoseAndDoseHistory() async throws {
        let baseTime = ISO8601DateFormatter().date(from: "2023-07-29T12:00:00Z")!
        let carbDate = baseTime.addingTimeInterval(.hours(-10))
        carbStore.carbHistory = [StoredCarbEntry(startDate: carbDate, quantity: .carbs(value: 20))]
        glucoseStore.storedGlucose = [StoredGlucoseSample(startDate: baseTime.addingTimeInterval(.minutes(-1)), quantity: .glucose(value: 100))]
        doseStore.doseHistory = []

        let override = TemporaryScheduleOverride(
            context: .custom,
            settings: TemporaryPresetSettings(targetRange: nil, insulinNeedsScaleFactor: 2),
            startDate: baseTime.addingTimeInterval(.hours(-11)),
            duration: .finite(.hours(2)),
            enactTrigger: .local,
            syncIdentifier: UUID()
        )
        temporaryPresetsManager.presetHistory.recordOverride(override, at: override.startDate)

        let input = try await loopDataManager.fetchData(for: baseTime)

        XCTAssertEqual(input.carbEntries.count, 1)
        let sensitivity = try XCTUnwrap(input.sensitivityMgdlPerUnit.closestPrior(to: carbDate))
        XCTAssertGreaterThan(sensitivity.endDate, carbDate)
        XCTAssertEqual(sensitivity.value, 22.5)
        XCTAssertEqual(input.carbRatio.closestPrior(to: carbDate)?.value, 5)
    }

    func testFavoriteSelectionCannotOverwriteAReplacementMeal() async throws {
        let viewModel = CarbEntryViewModel(delegate: loopDataManager)
        let savedFoods = viewModel.favoriteFoods
        defer { viewModel.favoriteFoods = savedFoods }
        viewModel.favoriteFoods = [StoredFavoriteFood(name: "Meal", carbsQuantity: LoopQuantity(unit: .gram, doubleValue: 35),
                                                     foodType: "🌮", absorptionTime: .hours(3))]
        viewModel.selectedFavoriteFoodIndex = 0
        let selected = expectation(description: "Favourite selection settled")
        RunLoop.main.perform { selected.fulfill() }
        await fulfillment(of: [selected], timeout: 2)
        XCTAssertEqual(viewModel.carbsQuantity, 35)

        // The person replaces the favourite with a fast meal, retaining its amount.
        let quantity = viewModel.carbsQuantity
        viewModel.selectedFavoriteFoodIndex = -1
        viewModel.carbsQuantity = quantity
        viewModel.usesCustomFoodType = false
        viewModel.selectedDefaultAbsorptionTimeEmoji = "🍭"
        viewModel.absorptionTime = .minutes(30)
        let settled = expectation(description: "Replacement meal settled")
        RunLoop.main.perform { settled.fulfill() }
        await fulfillment(of: [settled], timeout: 2)

        XCTAssertEqual(viewModel.carbsQuantity, 35)
        XCTAssertEqual(viewModel.absorptionTime, .minutes(30))
        XCTAssertFalse(viewModel.continueButtonDisabled)
    }

    func testHistoricalTargetsUseStoredProfilesAndEndedPresets() async throws {
        func target(_ low: Double, _ high: Double) -> ClosedRange<LoopQuantity> {
            LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: low)...LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: high)
        }
        let window = DateInterval(start: d(-.hours(3)), end: d(-.minutes(30)))
        let store = try await reportingSettingsStore([
            StoredSettings(date: window.start, glucoseTargetRangeSchedule: GlucoseRangeSchedule(
                unit: .milligramsPerDeciliter, dailyItems: [RepeatingScheduleValue(startTime: 0, value: DoubleRange(minValue: 100, maxValue: 110))], timeZone: .utcTimeZone)),
            StoredSettings(date: d(-.hours(2)), glucoseTargetRangeSchedule: GlucoseRangeSchedule(
                unit: .milligramsPerDeciliter, dailyItems: [RepeatingScheduleValue(startTime: 0, value: DoubleRange(minValue: 120, maxValue: 130))], timeZone: .utcTimeZone)),
        ])
        var preset = TemporaryScheduleOverride(context: .custom,
                                             settings: TemporaryPresetSettings(targetRange: target(150, 160), insulinNeedsScaleFactor: 1),
                                             startDate: d(-.minutes(150)), duration: .finite(.hours(2)),
                                             enactTrigger: .local, syncIdentifier: UUID())
        preset.actualEnd = .early(d(-.minutes(90)))
        temporaryPresetsManager.presetHistory.recordOverride(preset, at: d(-.minutes(150)))

        let bands = try await loopDataManager.glucoseTargetBands(in: window, settingsStore: store)
        XCTAssertEqual(bands, [
            TargetBand(start: window.start, end: d(-.minutes(150)), range: 100...110),
            TargetBand(start: d(-.minutes(150)), end: d(-.minutes(90)), range: 150...160),
            TargetBand(start: d(-.minutes(90)), end: window.end, range: 120...130),
        ])
    }

    func testTargetBandsAreUnknownBeforeTherapyIsConfigured() async throws {
        // Today's profile must not fill in a period whose saved settings had no profile.
        let store = try await reportingSettingsStore([StoredSettings(date: d(-.hours(4)))])
        let bands = try await loopDataManager.glucoseTargetBands(in: DateInterval(start: d(-.hours(3)), end: now), settingsStore: store)
        XCTAssertTrue(bands.isEmpty)
    }

    func testReportingSchedulesLeaveUnrecordedHistoryUnknown() async throws {
        let window = DateInterval(start: d(-.hours(4)), end: now)
        let first = window.start.addingTimeInterval(.hours(1))
        let missing = first.addingTimeInterval(.hours(1))
        let resumed = missing.addingTimeInterval(.hours(1))
        func profile(at date: Date, rate: Double, target: Double) -> StoredSettings {
            StoredSettings(date: date, glucoseTargetRangeSchedule: GlucoseRangeSchedule(
                unit: .milligramsPerDeciliter, dailyItems: [RepeatingScheduleValue(startTime: 0, value: DoubleRange(minValue: target, maxValue: target + 10))], timeZone: .utcTimeZone),
                           basalRateSchedule: BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: rate)], timeZone: .utcTimeZone))
        }
        let store = try await reportingSettingsStore([
            profile(at: first, rate: 1, target: 100),
            StoredSettings(date: missing),
            profile(at: resumed, rate: 2, target: 120),
        ])

        let basal = try await LoopHistoryProvider.basalHistory(in: window, from: store)
        let schedule = basal.map { LoopHistoryMath.ScheduleValue(start: $0.startDate, end: $0.endDate, rate: $0.value) }
        let delivered = LoopHistoryMath.basalSegments(window: window, schedule: schedule, deliveries: [],
                                                       programmedRates: schedule, recordsStart: window.start)
        XCTAssertEqual(delivered.reduce(0) { $0 + $1.units }, 3, accuracy: 1e-9,
                       "Only the two recorded hours can supply inferred basal, not the earlier time or missing profile")
        XCTAssertNil(LoopHistoryMath.scheduledUnits(basal.map { ScheduledBasalPoint(start: $0.startDate, end: $0.endDate, rate: $0.value) }, over: window))
        let targets = try await loopDataManager.glucoseTargetBands(in: window, settingsStore: store)
        XCTAssertEqual(targets, [TargetBand(start: first, end: missing, range: 100...110),
                                 TargetBand(start: resumed, end: window.end, range: 120...130)])

        // A query starting during a known profile still includes the setting saved before its start.
        let inside = DateInterval(start: first.addingTimeInterval(.minutes(30)), end: missing)
        let partial = try await LoopHistoryProvider.basalHistory(in: inside, from: store)
        XCTAssertEqual(partial.first?.startDate, inside.start)
        XCTAssertEqual(partial.reduce(0) { $0 + $1.value * $1.endDate.timeIntervalSince($1.startDate) / 3600 }, 0.5, accuracy: 1e-9)
        let before = DateInterval(start: window.start, end: first)
        let earlierBasal = try await LoopHistoryProvider.basalHistory(in: before, from: store)
        let earlierTargets = try await loopDataManager.glucoseTargetBands(in: before, settingsStore: store)
        XCTAssertTrue(earlierBasal.isEmpty)
        XCTAssertTrue(earlierTargets.isEmpty)
    }

    private func reportingSettingsStore(_ settings: [StoredSettings]) async throws -> SettingsStore {
        let store = SettingsStore(store: PersistenceController.mock(), expireAfter: .days(3650))
        for record in settings {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                store.storeSettings(record) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        }
        return store
    }

    func testHistoricalIOBUsesPresetAdjustedBasal() async throws {
        settingsProvider.basalHistory = [AbsoluteScheduleValue(startDate: d(-.hours(6)), endDate: now, value: 1.0)]
        let window = DateInterval(start: d(-.minutes(30)), end: now)

        for multiplier in [0.5, 1.5] {
            let preset = TemporaryScheduleOverride(
                context: .custom,
                settings: TemporaryPresetSettings(targetRange: nil, insulinNeedsScaleFactor: multiplier),
                startDate: d(-.hours(1)),
                duration: .finite(.hours(2)),
                enactTrigger: .local,
                syncIdentifier: UUID()
            )
            temporaryPresetsManager.presetHistory.recordOverride(preset, at: now)
            doseStore.doseHistory = [DoseEntry(type: .tempBasal, startDate: window.start, endDate: window.end,
                                              value: multiplier, unit: .unitsPerHour, doseId: nil)]

            let timeline = try await loopDataManager.insulinOnBoardTimeline(in: window)
            XCTAssertFalse(timeline.isEmpty)
            for value in timeline {
                XCTAssertEqual(value.value, 0, accuracy: 1e-9,
                               "Delivery matching a \(multiplier)× preset's basal must add no net IOB")
            }
        }
    }

    func testFetchDataWithHighInsulinNeedsPresetMitigation() async throws {
        var input = try await loopDataManager.fetchData(for: now)
        XCTAssertEqual(input.targetMgdl.count, 1)
        XCTAssertEqual(input.targetMgdl[0].value, 90...100)
        XCTAssertEqual(input.suspendThresholdMgdl, 75.0)

        let override = TemporaryScheduleOverride(
            context: .custom,
            settings: TemporaryPresetSettings(
                targetRange: nil,
                insulinNeedsScaleFactor: 1.75
            ),
            startDate: now.addingTimeInterval(.minutes(-1)),
            duration: .finite(.hours(2)),
            enactTrigger: .local,
            syncIdentifier: UUID()
        )

        temporaryPresetsManager.scheduleOverride = override

        input = try await loopDataManager.fetchData(for: now)
        XCTAssertEqual(input.targetMgdl.count, 1)
        XCTAssertEqual(input.targetMgdl[0].value, 110...110)
        XCTAssertEqual(input.suspendThresholdMgdl, 110.0)

    }

    // MARK: Last manual bolus

    private func manualBolus(_ units: Double, at date: Date, delivered: Double?, isMutable: Bool = false) -> DoseEntry {
        DoseEntry(type: .bolus, startDate: date, endDate: date.addingTimeInterval(.minutes(1)), value: units, unit: .units, deliveredUnits: delivered, automatic: false, isMutable: isMutable)
    }

    private func setUpDeliveredBolus() async {
        glucoseStore.storedGlucose = [StoredGlucoseSample(startDate: d(.minutes(-1)), quantity: .glucose(value: 120))]
        doseStore.doseHistory = [manualBolus(0.25, at: d(.minutes(-10)), delivered: 0.25)]
        await loopDataManager.updateDisplayState()
        XCTAssertEqual(loopDataManager.lastManualBolus?.amount, 0.25)
        XCTAssertEqual(loopDataManager.lastManualBolus?.startDate, d(.minutes(-10)))
    }

    func testLastManualBolusUnchangedWhenPumpRefusesBolus() async {
        await setUpDeliveredBolus()

        deliveryDelegate.bolusError = PumpManagerError.deviceState(nil)
        do {
            try await loopDataManager.enactBolus(units: 0.5, metadata: DoseMetadata(origin: .user), activationType: .manualNoRecommendation)
            XCTFail("Expected the refused bolus to throw")
        } catch {}
        await loopDataManager.updateDisplayState()

        XCTAssertEqual(loopDataManager.lastManualBolus?.amount, 0.25)
        XCTAssertEqual(loopDataManager.lastManualBolus?.startDate, d(.minutes(-10)))
    }

    func testLastManualBolusUnchangedWhenAcceptedBolusIsNeverRecorded() async throws {
        await setUpDeliveredBolus()

        // The pump accepts the command but never records the bolus.
        try await loopDataManager.enactBolus(units: 0.5, metadata: DoseMetadata(origin: .user), activationType: .manualNoRecommendation)
        XCTAssertEqual(loopDataManager.lastManualBolus?.amount, 0.25)

        await loopDataManager.updateDisplayState()
        XCTAssertEqual(loopDataManager.lastManualBolus?.amount, 0.25)
        XCTAssertEqual(loopDataManager.lastManualBolus?.startDate, d(.minutes(-10)))
    }

    func testLastManualBolusIgnoresBolusThatDeliveredNothing() async {
        await setUpDeliveredBolus()

        doseStore.doseHistory?.append(manualBolus(0.5, at: d(.minutes(-2)), delivered: 0))
        await loopDataManager.updateDisplayState()

        XCTAssertEqual(loopDataManager.lastManualBolus?.amount, 0.25)
        XCTAssertEqual(loopDataManager.lastManualBolus?.startDate, d(.minutes(-10)))
    }

    func testLastManualBolusShowsBolusInProgressThenDeliveredAmount() async {
        await setUpDeliveredBolus()

        doseStore.doseHistory?.append(manualBolus(0.5, at: d(.minutes(-1)), delivered: nil, isMutable: true))
        await loopDataManager.updateDisplayState()
        XCTAssertEqual(loopDataManager.lastManualBolus?.amount, 0.5)
        XCTAssertEqual(loopDataManager.lastManualBolus?.startDate, d(.minutes(-1)))

        // Canceled partway through: the label shows what was actually delivered.
        doseStore.doseHistory?[1] = manualBolus(0.5, at: d(.minutes(-1)), delivered: 0.2)
        await loopDataManager.updateDisplayState()
        XCTAssertEqual(loopDataManager.lastManualBolus?.amount, 0.2)
        XCTAssertEqual(loopDataManager.lastManualBolus?.startDate, d(.minutes(-1)))
    }

    func testLastManualBolusShowsBolusMissingFromAlgorithmInput() async {
        await setUpDeliveredBolus()

        // When recent insulin is estimated from reservoir readings, the algorithm input leaves out a bolus
        // the pump has reported but not yet reconciled. The bolus records still have it.
        doseStore.bolusHistory = (doseStore.doseHistory ?? []) + [manualBolus(0.5, at: d(.minutes(-1)), delivered: 0.5)]
        await loopDataManager.updateDisplayState()

        XCTAssertEqual(loopDataManager.lastManualBolus?.amount, 0.5)
        XCTAssertEqual(loopDataManager.lastManualBolus?.startDate, d(.minutes(-1)))
    }

    func testLastManualBolusIsNewestBolusWhateverTheRecordOrder() async {
        await setUpDeliveredBolus()

        doseStore.bolusHistory = [manualBolus(0.5, at: d(.minutes(-1)), delivered: 0.5)] + (doseStore.doseHistory ?? [])
        await loopDataManager.updateDisplayState()

        XCTAssertEqual(loopDataManager.lastManualBolus?.amount, 0.5)
        XCTAssertEqual(loopDataManager.lastManualBolus?.startDate, d(.minutes(-1)))
    }

    func testLastManualBolusClearsWhenBolusIsDeleted() async {
        await setUpDeliveredBolus()

        doseStore.doseHistory = []
        await loopDataManager.updateDisplayState()

        XCTAssertNil(loopDataManager.lastManualBolus)
    }
}

extension LoopDataManagerTests {
    public var bundle: Bundle {
        return Bundle(for: type(of: self))
    }

    public func loadFixture<T>(_ resourceName: String) -> T {
        let path = bundle.path(forResource: resourceName, ofType: "json")!
        return try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path)), options: []) as! T
    }
    
    func loadBasalRateScheduleFixture(_ resourceName: String) -> BasalRateSchedule {
        let fixture: [JSONDictionary] = loadFixture(resourceName)

        let items = fixture.map {
            return RepeatingScheduleValue(startTime: TimeInterval(minutes: $0["minutes"] as! Double), value: $0["rate"] as! Double)
        }

        return BasalRateSchedule(dailyItems: items, timeZone: .utcTimeZone)!
    }
}

extension LoopQuantity {
    static func glucose(value: Double) -> LoopQuantity {
        return .init(unit: .milligramsPerDeciliter, doubleValue: value)
    }

    static func carbs(value: Double) -> LoopQuantity {
        return .init(unit: .gram, doubleValue: value)
    }

}

extension LoopDataManager {
    var eventualBG: Double? {
        displayState.output?.predictedGlucose.last?.mgdl
    }
}

extension StoredGlucoseSample {
    static func from(fixture: FixtureGlucoseSample) -> StoredGlucoseSample {
        return StoredGlucoseSample(
            startDate: fixture.startDate,
            quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: fixture.mgdl),
            isDisplayOnly: fixture.isDisplayOnly,
            wasUserEntered: fixture.wasUserEntered
        )
    }
}

extension DoseEntry {
    static func from(fixture: FixtureInsulinDose) -> DoseEntry {
        return DoseEntry(
            type: fixture.deliveryType == .bolus ? .bolus : .basal,
            startDate: fixture.startDate,
            endDate: fixture.endDate,
            value: fixture.volume,
            unit: .units,
            doseId: nil
        )
    }
}

extension StoredCarbEntry {
    static func from(fixture: FixtureCarbEntry) -> StoredCarbEntry {
        return StoredCarbEntry(
            startDate: fixture.startDate,
            quantity: LoopQuantity(unit: .gram, doubleValue: fixture.grams),
            foodType: fixture.foodType,
            absorptionTime: fixture.absorptionTime
        )
    }
}
