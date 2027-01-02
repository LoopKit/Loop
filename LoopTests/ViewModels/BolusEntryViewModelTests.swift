//
//  BolusEntryViewModelTests.swift
//  LoopTests
//
//  Created by Rick Pasetto on 9/28/20.
//  Copyright © 2020 LoopKit Authors. All rights reserved.
//

import HealthKit
import LoopAlgorithm
@testable import LoopCore
import LoopKit
import LoopKitUI
import SwiftUI
import XCTest

@testable import Loop

@MainActor
class BolusEntryViewModelTests: XCTestCase {
   
    // Some of the tests depend on a date on the hour
    static let now = ISO8601DateFormatter().date(from: "2020-03-11T07:00:00-0700")!
    static let exampleStartDate = now - .hours(2)
    static let exampleEndDate = now - .hours(1)
    static fileprivate let exampleGlucoseValue = SimpleGlucoseValue(startDate: exampleStartDate, quantity: exampleManualGlucoseQuantity)
    static let exampleManualGlucoseQuantity = LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 123.4)
    static let exampleManualGlucoseSample =
        HKQuantitySample(type: HKQuantityType.quantityType(forIdentifier: .bloodGlucose)!,
                         quantity: exampleManualGlucoseQuantity.hkQuantity,
                         start: exampleStartDate,
                         end: exampleEndDate)
    static let exampleManualStoredGlucoseSample = StoredGlucoseSample(sample: exampleManualGlucoseSample)

    static let exampleCGMGlucoseQuantity = LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 100.4)
    static let exampleCGMGlucoseSample =
    HKQuantitySample(type: HKQuantityType.quantityType(forIdentifier: .bloodGlucose)!,
                         quantity: exampleCGMGlucoseQuantity.hkQuantity,
                         start: exampleStartDate,
                         end: exampleEndDate)

    static let exampleCarbQuantity = LoopQuantity(unit: .gram, doubleValue: 234.5)
    
    static let exampleBolusQuantity = LoopQuantity(unit: .internationalUnit, doubleValue: 1.0)
    static let noBolus = LoopQuantity(unit: .internationalUnit, doubleValue: 0.0)

    static let exampleGlucoseRangeSchedule = GlucoseRangeSchedule(unit: .milligramsPerDeciliter, dailyItems: [
        RepeatingScheduleValue(startTime: TimeInterval(0), value: DoubleRange(minValue: 100, maxValue: 110)),
        RepeatingScheduleValue(startTime: TimeInterval(28800), value: DoubleRange(minValue: 90, maxValue: 100)),
        RepeatingScheduleValue(startTime: TimeInterval(75600), value: DoubleRange(minValue: 100, maxValue: 110))
    ], timeZone: .utcTimeZone)!

    static let mockUUID = UUID()

    static let exampleScheduleOverrideSettings = TemporaryPresetSettings(unit: .millimolesPerLiter, targetRange: nil, insulinNeedsScaleFactor: nil)
    static let examplePreMealOverride = TemporaryScheduleOverride(context: .preMeal, settings: exampleScheduleOverrideSettings, startDate: exampleStartDate, duration: .indefinite, enactTrigger: .local, syncIdentifier: mockUUID)
    static let exampleCustomScheduleOverride = TemporaryScheduleOverride(context: .custom, settings: exampleScheduleOverrideSettings, startDate: exampleStartDate, duration: .indefinite, enactTrigger: .local, syncIdentifier: mockUUID)
    
    var bolusEntryViewModel: BolusEntryViewModel!
    fileprivate var delegate: MockBolusEntryViewModelDelegate!
    var now: Date = BolusEntryViewModelTests.now

    let mockOriginalCarbEntry = StoredCarbEntry(
        startDate: BolusEntryViewModelTests.exampleStartDate,
        quantity: BolusEntryViewModelTests.exampleCarbQuantity,
        uuid: UUID(),
        provenanceIdentifier: "provenanceIdentifier",
        syncIdentifier: "syncIdentifier",
        syncVersion: 0,
        foodType: "foodType",
        absorptionTime: 1,
        createdByCurrentApp: true,
        userCreatedDate: BolusEntryViewModelTests.now,
        userUpdatedDate: BolusEntryViewModelTests.now)
    let mockPotentialCarbEntry = NewCarbEntry(syncIdentifier: "newSyncIdentifier", quantity: BolusEntryViewModelTests.exampleCarbQuantity, startDate: BolusEntryViewModelTests.exampleStartDate, foodType: "foodType", absorptionTime: 1)
    let mockCarbEntryUpdate = CarbEntryUpdate(quantity: BolusEntryViewModelTests.exampleCarbQuantity, startDate: BolusEntryViewModelTests.exampleStartDate, foodType: "foodType", absorptionTime: 1)
    var mockCarbEntryEdit: CarbEntryChange { .edit(mockOriginalCarbEntry, mockCarbEntryUpdate) }
    let mockFinalCarbEntry = StoredCarbEntry(
        startDate: BolusEntryViewModelTests.exampleStartDate,
        quantity: BolusEntryViewModelTests.exampleCarbQuantity,
        uuid: UUID(),
        provenanceIdentifier: "provenanceIdentifier",
        syncIdentifier: "syncIdentifier",
        syncVersion: 1,
        foodType: "foodType",
        absorptionTime: 1, 
        createdByCurrentApp: true,
        userCreatedDate: BolusEntryViewModelTests.now,
        userUpdatedDate: BolusEntryViewModelTests.now)
    let mockUUID = BolusEntryViewModelTests.mockUUID.uuidString
    let queue = DispatchQueue(label: "BolusEntryViewModelTests")
    var saveAndDeliverSuccess = false

    var mockDeliveryDelegate = MockDeliveryDelegate()

    override func setUp(completion: @escaping (Error?) -> Void) {
        now = Self.now
        delegate = MockBolusEntryViewModelDelegate()
        delegate.mostRecentGlucoseDataDate = now
        delegate.mostRecentPumpDataDate = now
        saveAndDeliverSuccess = false
        Task {
            await setUpViewModel()
            completion(nil)
        }
    }

    func setUpViewModel(carbEntryChange: CarbEntryChange? = nil, selectedCarbAbsorptionTimeEmoji: String? = nil) async {
        bolusEntryViewModel = BolusEntryViewModel(delegate: delegate,
                                                  now: { self.now },
                                                  screenWidth: 512,
                                                  debounceIntervalMilliseconds: 0,
                                                  uuidProvider: { self.mockUUID },
                                                  timeZone: TimeZone(abbreviation: "GMT")!,
                                                  carbEntryChange: carbEntryChange,
                                                  selectedCarbAbsorptionTimeEmoji: selectedCarbAbsorptionTimeEmoji)
        bolusEntryViewModel.authenticationHandler = { _ in return true }
        
        bolusEntryViewModel.maximumBolus = LoopQuantity(unit: .internationalUnit, doubleValue: 10)

        bolusEntryViewModel.deliveryDelegate = mockDeliveryDelegate

        await bolusEntryViewModel.generateRecommendationAndStartObserving()
    }

    // MARK: Prediction without the bolus

    private func prediction(_ values: [Double]) -> [PredictedGlucoseValue] {
        values.enumerated().map {
            PredictedGlucoseValue(startDate: now.addingTimeInterval(.minutes(5 * Double($0.offset))), quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: $0.element))
        }
    }

    func testBolusIsComparedForWhatThePumpCanGive() async throws {
        bolusEntryViewModel.comparesPredictionWithoutBolus = true
        bolusEntryViewModel.updateEnteredBolus(1.06)
        await bolusEntryViewModel.update()
        XCTAssertEqual(try XCTUnwrap(bolusEntryViewModel.bolusComparison).units, 1.05, accuracy: 0.0001)
        XCTAssertTrue(delegate.predictedDoses.contains { abs($0 - 1.05) < 0.0001 })
    }

    // MARK: Recommendations for an earlier reading

    func testRecommendationForAnEarlierReadingIsDropped() async throws {
        await bolusEntryViewModel.generateRecommendationAndStartObserving()
        XCTAssertTrue(bolusEntryViewModel.isRecommendationCurrent)
        let before = bolusEntryViewModel.recommendedBolus

        // The reading is deleted while Loop is still recommending for it.
        delegate.recommendationResult = .success(ManualBolusRecommendation(amount: 7, notice: nil))
        delegate.duringRecommendation = { [unowned self] in
            self.delegate.duringRecommendation = nil
            self.bolusEntryViewModel.manualGlucoseQuantity = nil
        }
        await bolusEntryViewModel.update()
        XCTAssertFalse(bolusEntryViewModel.isRecommendationCurrent)
        XCTAssertEqual(bolusEntryViewModel.recommendedBolus, before)
    }

    func testAChangeOfReadingWarnsOnlyWhenLoopMadeIt() async throws {
        func fingerstick() async {
            bolusEntryViewModel.activeAlert = nil
            delegate.mostRecentGlucoseDataDate = .distantPast
            delegate.recommendationResult = .success(ManualBolusRecommendation(amount: 2, notice: nil))
            bolusEntryViewModel.isManualGlucoseEntryEnabled = true
            bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity
            await bolusEntryViewModel.update()
            bolusEntryViewModel.activeAlert = nil
            delegate.recommendationResult = .success(ManualBolusRecommendation(amount: 7, notice: nil))
        }

        await fingerstick()
        bolusEntryViewModel.manualGlucoseQuantity = nil
        await bolusEntryViewModel.update()
        XCTAssertNil(bolusEntryViewModel.activeAlert, "The person deleted the reading")

        // The CGM is back, so Loop drops the reading.
        await fingerstick()
        delegate.mostRecentGlucoseDataDate = now
        await bolusEntryViewModel.update()
        XCTAssertFalse(bolusEntryViewModel.isManualGlucoseEntryEnabled)
        XCTAssertEqual(bolusEntryViewModel.recommendedBolus?.doubleValue(for: .internationalUnit), 7)
        XCTAssertEqual(bolusEntryViewModel.activeAlert, .recommendationChanged)
    }

    func testBolusIsNotComparedUnlessAsked() async throws {
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity
        await bolusEntryViewModel.update()
        XCTAssertNil(bolusEntryViewModel.bolusComparison)
        XCTAssertEqual(delegate.predictedDoses.last, 1, "Only the prediction with the bolus should run")
    }

    func testBolusComparisonHasBothPredictionsAndLeavesTheDecisionAlone() async throws {
        delegate.prediction = prediction([150, 120, 90])
        delegate.predictionWithoutDose = prediction([150, 180, 210])
        bolusEntryViewModel.comparesPredictionWithoutBolus = true
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity
        await bolusEntryViewModel.update()

        let comparison = try XCTUnwrap(bolusEntryViewModel.bolusComparison)
        XCTAssertEqual(comparison.units, 1)
        XCTAssertEqual(comparison.withBolus.map { $0.quantity.doubleValue(for: .milligramsPerDeciliter) }, [150, 120, 90])
        XCTAssertEqual(comparison.withoutBolus.map { $0.quantity.doubleValue(for: .milligramsPerDeciliter) }, [150, 180, 210])
        // The prediction stored with the decision is the one with the bolus.
        XCTAssertEqual(bolusEntryViewModel.predictedGlucoseValues.map { $0.quantity.doubleValue(for: .milligramsPerDeciliter) }, [150, 120, 90])
    }

    func testBolusComparisonWithNoBolusIsOnePrediction() async throws {
        delegate.prediction = prediction([150, 160])
        delegate.predictionWithoutDose = prediction([1, 1])
        bolusEntryViewModel.comparesPredictionWithoutBolus = true
        await bolusEntryViewModel.update()
        let comparison = try XCTUnwrap(bolusEntryViewModel.bolusComparison)
        XCTAssertEqual(comparison.units, 0)
        XCTAssertEqual(comparison.withoutBolus.map(\.quantity), comparison.withBolus.map(\.quantity))
    }

    func testBolusOutcomeFindsWhenGlucoseDropsBelowTheSafetyLimit() throws {
        let limit = LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 75)
        func outcome(_ with: [Double]) throws -> BolusOutcome {
            try XCTUnwrap(BolusOutcome(.init(units: 2, withBolus: prediction(with), withoutBolus: prediction(with.map { $0 + 40 })), readings: [], safetyLimit: limit, now: now))
        }
        XCTAssertNil(try outcome([150, 100, 75]).low)
        XCTAssertEqual(try outcome([150, 100, 74, -60]).low?.date, now.addingTimeInterval(.minutes(10)))
        XCTAssertNil(BolusOutcome(.init(units: 2, withBolus: [], withoutBolus: []), readings: [], safetyLimit: limit, now: now))
    }

    func testBolusOutcomeSaysWhenGlucoseIsAlreadyLow() throws {
        let reading = SimpleGlucoseValue(startDate: now.addingTimeInterval(.minutes(-3)), quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 70))
        let outcome = try XCTUnwrap(BolusOutcome(.init(units: 0, withBolus: prediction([80, 110]), withoutBolus: prediction([80, 110])), readings: [reading],
                                                 safetyLimit: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 75), now: now))
        XCTAssertEqual(outcome.low?.isNow, true)
    }

    func testDeletedFingerstickIsNotUsed() async throws {
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity
        XCTAssertNotNil(bolusEntryViewModel.manualGlucoseSample)
        bolusEntryViewModel.manualGlucoseQuantity = nil
        XCTAssertNil(bolusEntryViewModel.manualGlucoseSample)
    }

    func testAmountFollowsTheRecommendationUntilEdited() {
        let format = { (units: Double) in "\(units)" }
        var amount = BolusAmount()
        amount.recommendationUpdated(nil, format: format)
        XCTAssertEqual(amount.text, "")
        amount.recommendationUpdated(4.4, format: format)
        XCTAssertEqual(amount.text, "4.4")
        amount.recommendationUpdated(3.9, format: format)
        XCTAssertEqual(amount.text, "3.9")
        XCTAssertFalse(amount.wasCleared)
        amount.recommendationUpdated(0, format: format)
        XCTAssertEqual(amount.text, "")
    }

    func testAmountChangedByHandIsClearedOnlyWhenTheRecommendationChanges() {
        let format = { (units: Double) in "\(units)" }
        var amount = BolusAmount()
        amount.recommendationUpdated(4.4, format: format)
        amount.edit("1.")
        // Loop publishes on every update. The same recommendation mustn't wipe "1." and let "5" become the amount.
        amount.recommendationUpdated(4.4, format: format)
        XCTAssertEqual(amount.text, "1.")
        XCTAssertFalse(amount.wasCleared)

        for changed in [3.9, 0, nil] {
            amount.edit("1.5")
            amount.recommendationUpdated(changed, format: format)
            XCTAssertEqual(amount.text, "")
            XCTAssertTrue(amount.wasCleared)
        }
        amount.follow(3.9, format: format)
        XCTAssertEqual(amount.text, "3.9")
        XCTAssertFalse(amount.edited)
    }

    func testBolusScreenStepsToTheNextTenth() {
        XCTAssertEqual(BolusAmount.step(from: 4.35, up: true, by: 0.1, maximum: 10), 4.4)
        XCTAssertEqual(BolusAmount.step(from: 4.35, up: false, by: 0.1, maximum: 10), 4.3)
        XCTAssertEqual(BolusAmount.step(from: 0.3, up: false, by: 0.1, maximum: 10), 0.2)
        XCTAssertEqual(BolusAmount.step(from: 0.3, up: true, by: 0.1, maximum: 10), 0.4)
        XCTAssertEqual(BolusAmount.step(from: 0.05, up: false, by: 0.1, maximum: 10), 0)
        XCTAssertEqual(BolusAmount.step(from: 9.95, up: true, by: 0.1, maximum: 9.98), 9.98)
        // Every tenth survives the trip through the formatter, which rounds down.
        for tenths in 1...300 {
            let units = BolusAmount.step(from: Double(tenths - 1) / 10, up: true, by: 0.1, maximum: 30)
            bolusEntryViewModel.updateEnteredBolus(bolusEntryViewModel.formatBolusAmount(units))
            XCTAssertEqual(bolusEntryViewModel.enteredBolusAmount, Double(tenths) / 10, accuracy: 1e-9)
        }
    }

    func testInitialConditions() throws {
        XCTAssertEqual(0, bolusEntryViewModel.glucoseValues.count)
        XCTAssertEqual(0, bolusEntryViewModel.predictedGlucoseValues.count)
        XCTAssertNil(bolusEntryViewModel.activeCarbs)
        XCTAssertNil(bolusEntryViewModel.activeInsulin)
        XCTAssertEqual(bolusEntryViewModel.targetGlucoseSchedule, BolusEntryViewModelTests.exampleGlucoseRangeSchedule)
        XCTAssertNil(bolusEntryViewModel.preMealOverride)
        XCTAssertNil(bolusEntryViewModel.scheduleOverride)
       
        XCTAssertFalse(bolusEntryViewModel.isManualGlucoseEntryEnabled)

        XCTAssertNil(bolusEntryViewModel.manualGlucoseQuantity)
        XCTAssertEqual(LoopQuantity(unit: .internationalUnit, doubleValue: 0), bolusEntryViewModel.recommendedBolus)
        XCTAssertEqual(LoopQuantity(unit: .internationalUnit, doubleValue: 0), bolusEntryViewModel.enteredBolus)

        XCTAssertNil(bolusEntryViewModel.activeAlert)
        XCTAssertNil(bolusEntryViewModel.activeNotice)
    }
    
    func testChartDateInterval() throws {
        // TODO: Test different screen widths
        // TODO: Test different insulin models
        // TODO: Test different chart history settings
        let expected = DateInterval(start: now - .hours(2), duration: .hours(8))
        XCTAssertEqual(expected, bolusEntryViewModel.chartDateInterval)
    }

    // MARK: updating state

    func testUpdateDisableManualGlucoseEntryIfNecessaryStaleGlucose() async throws {
        delegate.mostRecentGlucoseDataDate = Date.distantPast
        bolusEntryViewModel.isManualGlucoseEntryEnabled = true
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity
        await bolusEntryViewModel.update()
        XCTAssertTrue(bolusEntryViewModel.isManualGlucoseEntryEnabled)
        XCTAssertEqual(Self.exampleManualGlucoseQuantity, bolusEntryViewModel.manualGlucoseQuantity)
        XCTAssertNil(bolusEntryViewModel.activeAlert)
    }

    func testUpdateGlucoseValues() async throws {
        XCTAssertEqual(0, bolusEntryViewModel.glucoseValues.count)
        delegate.loopStateInput.glucoseHistory = [StoredGlucoseSample(sample: Self.exampleCGMGlucoseSample)]
        await bolusEntryViewModel.update()
        XCTAssertEqual(1, bolusEntryViewModel.glucoseValues.count)
        XCTAssertEqual([100.4], bolusEntryViewModel.glucoseValues.map {
            return $0.quantity.doubleValue(for: .milligramsPerDeciliter)
        })
    }
    
    func testUpdateGlucoseValuesWithManual() async throws {
        XCTAssertEqual(0, bolusEntryViewModel.glucoseValues.count)
        bolusEntryViewModel.manualGlucoseQuantity = .glucose(value: 123)
        delegate.loopStateInput.glucoseHistory = [.mock(100, at: now.addingTimeInterval(-.minutes(5)))]
        await bolusEntryViewModel.update()
        XCTAssertEqual([100, 123], bolusEntryViewModel.glucoseValues.map {
            return $0.quantity.doubleValue(for: .milligramsPerDeciliter)
        })
    }
    
    func testManualEntryClearsEnteredBolus() throws {
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity
        XCTAssertEqual(LoopQuantity(unit: .internationalUnit, doubleValue: 0), bolusEntryViewModel.enteredBolus)
    }
    
    func testUpdatePredictedGlucoseValues() async throws {
        do {
            let input = try await delegate.fetchData(for: Self.exampleStartDate, presumePresetEndingNow: false, ensureDosingCoverageStart: nil, ensureCarbCoverageStart: nil, projectOngoingDoses: false)
            let prediction = try input.predictGlucose()
            await bolusEntryViewModel.update()
            XCTAssertEqual(prediction, bolusEntryViewModel.predictedGlucoseValues.map { LoopAlgorithm.PredictedGlucoseValue(startDate: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter)) })
        } catch {
            XCTFail("Unable to generate prediction")
        }
    }
    
    func testUpdatePredictedGlucoseValuesWithManual() async throws {
        do {
            let input = try await delegate.fetchData(for: Self.exampleStartDate, presumePresetEndingNow: false, ensureDosingCoverageStart: nil, ensureCarbCoverageStart: nil, projectOngoingDoses: false)
            let prediction = try input.predictGlucose()
            await bolusEntryViewModel.update()
            bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity
            XCTAssertEqual(prediction, bolusEntryViewModel.predictedGlucoseValues.map { LoopAlgorithm.PredictedGlucoseValue(startDate: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter)) })
        } catch {
            XCTFail("Unable to generate prediction")
        }
    }
    
    func testUpdateSettings() async throws {
        XCTAssertNil(bolusEntryViewModel.preMealOverride)
        XCTAssertNil(bolusEntryViewModel.scheduleOverride)
        XCTAssertEqual(bolusEntryViewModel.targetGlucoseSchedule, BolusEntryViewModelTests.exampleGlucoseRangeSchedule)
        let newGlucoseTargetRangeSchedule = GlucoseRangeSchedule(unit: .milligramsPerDeciliter, dailyItems: [
            RepeatingScheduleValue(startTime: TimeInterval(0), value: DoubleRange(minValue: 100, maxValue: 110)),
            RepeatingScheduleValue(startTime: TimeInterval(28800), value: DoubleRange(minValue: 90, maxValue: 100)),
            RepeatingScheduleValue(startTime: TimeInterval(75600), value: DoubleRange(minValue: 100, maxValue: 110))
        ], timeZone: .utcTimeZone)!
        let newSettings = StoredSettings(dosingEnabled: true,
                                       glucoseTargetRangeSchedule: newGlucoseTargetRangeSchedule,
                                       maximumBasalRatePerHour: 1.0,
                                       maximumBolus: 10.0,
                                       suspendThreshold: GlucoseThreshold(unit: .milligramsPerDeciliter, value: 100.0))
        let settings = TemporaryPresetSettings(unit: .millimolesPerLiter, targetRange: nil, insulinNeedsScaleFactor: nil)
        delegate.preMealOverride = TemporaryScheduleOverride(context: .preMeal, settings: settings, startDate: Self.exampleStartDate, duration: .indefinite, enactTrigger: .local, syncIdentifier: UUID())
        delegate.scheduleOverride = TemporaryScheduleOverride(context: .custom, settings: settings, startDate: Self.exampleStartDate, duration: .indefinite, enactTrigger: .local, syncIdentifier: UUID())
        delegate.settings = newSettings
        bolusEntryViewModel.updateSettings()
        await bolusEntryViewModel.update()

        XCTAssertEqual(delegate.preMealOverride, bolusEntryViewModel.preMealOverride)
        XCTAssertEqual(delegate.scheduleOverride, bolusEntryViewModel.scheduleOverride)
        XCTAssertEqual(newGlucoseTargetRangeSchedule, bolusEntryViewModel.targetGlucoseSchedule)
    }

    func testUpdateSettingsWithCarbs() async throws {
        await setUpViewModel(carbEntryChange: mockCarbEntryEdit)
        XCTAssertNil(bolusEntryViewModel.preMealOverride)
        XCTAssertNil(bolusEntryViewModel.scheduleOverride)
        XCTAssertEqual(bolusEntryViewModel.targetGlucoseSchedule, BolusEntryViewModelTests.exampleGlucoseRangeSchedule)
        let newGlucoseTargetRangeSchedule = GlucoseRangeSchedule(unit: .milligramsPerDeciliter, dailyItems: [
            RepeatingScheduleValue(startTime: TimeInterval(0), value: DoubleRange(minValue: 100, maxValue: 110)),
            RepeatingScheduleValue(startTime: TimeInterval(28800), value: DoubleRange(minValue: 90, maxValue: 100)),
            RepeatingScheduleValue(startTime: TimeInterval(75600), value: DoubleRange(minValue: 100, maxValue: 110))
        ], timeZone: .utcTimeZone)!
        let newSettings = StoredSettings(dosingEnabled: true,
                                       glucoseTargetRangeSchedule: newGlucoseTargetRangeSchedule,
                                       maximumBasalRatePerHour: 1.0,
                                       maximumBolus: 10.0,
                                       suspendThreshold: GlucoseThreshold(unit: .milligramsPerDeciliter, value: 100.0))
        delegate.preMealOverride = Self.examplePreMealOverride
        delegate.scheduleOverride = Self.exampleCustomScheduleOverride
        delegate.settings = newSettings
        bolusEntryViewModel.updateSettings()

        // Pre-meal override should be ignored if we have carbs (LOOP-1964), and cleared in settings
        XCTAssertEqual(delegate.scheduleOverride, bolusEntryViewModel.scheduleOverride)
        XCTAssertEqual(newGlucoseTargetRangeSchedule, bolusEntryViewModel.targetGlucoseSchedule)
        
        // ... but restored if we cancel without bolusing
        bolusEntryViewModel = nil
    }
    
    func testManualGlucoseIncludedInAlgorithmRun() async throws {
        bolusEntryViewModel.manualGlucoseQuantity = .glucose(value: 123)
        await bolusEntryViewModel.update()

        XCTAssertEqual(123, delegate.manualGlucoseSampleForBolusRecommendation?.quantity.doubleValue(for: .milligramsPerDeciliter))
    }
    
    func testUpdateInsulinOnBoard() async throws {
        delegate.activeInsulin = InsulinValue(startDate: Self.exampleStartDate, value: 1.5)
        XCTAssertNil(bolusEntryViewModel.activeInsulin)
        await bolusEntryViewModel.update()
        XCTAssertEqual(LoopQuantity(unit: .internationalUnit, doubleValue: 1.5), bolusEntryViewModel.activeInsulin)
    }
    
    func testUpdateCarbsOnBoard() async throws {
        delegate.activeCarbs = CarbValue(startDate: Self.exampleStartDate, endDate: Self.exampleEndDate, value: Self.exampleCarbQuantity.doubleValue(for: .gram))
        XCTAssertNil(bolusEntryViewModel.activeCarbs)
        await bolusEntryViewModel.update()
        XCTAssertEqual(Self.exampleCarbQuantity, bolusEntryViewModel.activeCarbs)
    }
    
    func testUpdateCarbsOnBoardFailure() async throws {
        delegate.activeCarbs = nil
        await bolusEntryViewModel.update()
        XCTAssertNil(bolusEntryViewModel.activeCarbs)
    }

    func testUpdateRecommendedBolusNoNotice() async throws {
        let originalCarbEntry = StoredCarbEntry.mock(50, at: now.addingTimeInterval(-.minutes(5)))
        let editedCarbEntry = CarbEntryUpdate.mock(40, at: now.addingTimeInterval(-.minutes(5)))

        delegate.loopStateInput.carbEntries = [originalCarbEntry]

        await setUpViewModel(carbEntryChange: .edit(originalCarbEntry, editedCarbEntry))

        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        let recommendation = ManualBolusRecommendation(amount: 1.25)
        delegate.recommendationResult = .success(recommendation)

        await bolusEntryViewModel.update()

        XCTAssertTrue(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNotNil(recommendedBolus)
        XCTAssertEqual(recommendation.amount, recommendedBolus?.doubleValue(for: .internationalUnit))

        XCTAssertEqual(delegate.carbEntryChangeForBolusRecommendation?.originalEntry?.quantity, originalCarbEntry.quantity)
        XCTAssertEqual(delegate.carbEntryChangeForBolusRecommendation?.quantity, editedCarbEntry.quantity)
        XCTAssertNil(delegate.manualGlucoseSampleForBolusRecommendation)

        XCTAssertNil(bolusEntryViewModel.activeNotice)
    }
            
    func testUpdateRecommendedBolusWithNotice() async throws {
        delegate.settings.suspendThreshold = GlucoseThreshold(unit: .milligramsPerDeciliter, value: Self.exampleCGMGlucoseQuantity.doubleValue(for: .milligramsPerDeciliter))
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        let recommendation = ManualBolusRecommendation(
            amount: 1.25,
            notice: BolusRecommendationNotice.glucoseBelowSuspendThreshold(minGlucose: Self.exampleGlucoseValue)
        )
        delegate.recommendationResult = .success(recommendation)
        await bolusEntryViewModel.update()
        XCTAssertTrue(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNotNil(recommendedBolus)
        XCTAssertEqual(recommendation.amount, recommendedBolus?.doubleValue(for: .internationalUnit))
        XCTAssertEqual(BolusEntryViewModel.Notice.predictedGlucoseBelowSuspendThreshold(suspendThreshold: Self.exampleCGMGlucoseQuantity), bolusEntryViewModel.activeNotice)
    }
    
    func testUpdateRecommendedBolusWithNoticeMissingSuspendThreshold() async throws {
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        delegate.settings.suspendThreshold = nil
        let recommendation = ManualBolusRecommendation(amount: 1.25, notice: BolusRecommendationNotice.glucoseBelowSuspendThreshold(minGlucose: Self.exampleGlucoseValue))
        delegate.recommendationResult = .success(recommendation)
        await bolusEntryViewModel.update()
        XCTAssertTrue(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNotNil(recommendedBolus)
        XCTAssertEqual(recommendation.amount, recommendedBolus?.doubleValue(for: .internationalUnit))
        XCTAssertNil(bolusEntryViewModel.activeNotice)
    }

    func testUpdateRecommendedBolusWithOtherNotice() async throws {
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        let recommendation = ManualBolusRecommendation(amount: 1.25, notice: BolusRecommendationNotice.currentGlucoseBelowTarget(glucose: Self.exampleGlucoseValue))
        delegate.recommendationResult = .success(recommendation)
        await bolusEntryViewModel.update()
        XCTAssertTrue(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNotNil(recommendedBolus)
        XCTAssertEqual(recommendation.amount, recommendedBolus?.doubleValue(for: .internationalUnit))
        XCTAssertNil(bolusEntryViewModel.activeNotice)
    }
        
    func testMissingCarbScheduleClearsPreviousRecommendation() async throws {
        for detail: ConfigurationErrorDetail in [.carbRatioSchedule, .insulinSensitivitySchedule] {
            delegate.recommendationResult = .success(ManualBolusRecommendation(amount: 1.25))
            await bolusEntryViewModel.update()
            XCTAssertNotNil(bolusEntryViewModel.recommendedBolus)

            delegate.recommendationResult = .failure(LoopError.configurationError(detail))
            await bolusEntryViewModel.update()
            XCTAssertNil(bolusEntryViewModel.recommendedBolus)
            XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        }
    }

    func testUpdateRecommendedBolusThrowsMissingDataError() async throws {
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        delegate.recommendationResult = .failure(LoopError.missingDataError(.glucose))
        await bolusEntryViewModel.update()
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNil(recommendedBolus)
        XCTAssertEqual(.staleGlucoseData, bolusEntryViewModel.activeNotice)
    }
    
    func testUpdateRecommendedBolusThrowsPumpDataTooOld() async throws {
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        delegate.recommendationResult = .failure(LoopError.pumpDataTooOld(date: now))
        await bolusEntryViewModel.update()
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNil(recommendedBolus)
        XCTAssertEqual(.stalePumpData, bolusEntryViewModel.activeNotice)
    }

    func testUpdateRecommendedBolusThrowsGlucoseTooOld() async throws {
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        delegate.recommendationResult = .failure(LoopError.glucoseTooOld(date: now))
        await bolusEntryViewModel.update()
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNil(recommendedBolus)
        XCTAssertEqual(.staleGlucoseData, bolusEntryViewModel.activeNotice)
    }

    func testUpdateRecommendedBolusThrowsInvalidFutureGlucose() async throws {
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        delegate.recommendationResult = .failure(LoopError.invalidFutureGlucose(date: now))
        await bolusEntryViewModel.update()
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNil(recommendedBolus)
        XCTAssertEqual(.futureGlucoseData, bolusEntryViewModel.activeNotice)
    }

    func testUpdateRecommendedBolusThrowsOtherError() async throws {
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        delegate.recommendationResult = .failure(LoopError.pumpSuspended)
        await bolusEntryViewModel.update()
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNil(recommendedBolus)
        XCTAssertNil(bolusEntryViewModel.activeNotice)
    }
    
    func testUpdateRecommendedBolusWithManual() async throws {
        let originalCarbEntry = StoredCarbEntry.mock(50, at: now.addingTimeInterval(-.minutes(5)))
        let editedCarbEntry = CarbEntryUpdate.mock(40, at: now.addingTimeInterval(-.minutes(5)))

        delegate.loopStateInput.carbEntries = [originalCarbEntry]

        await setUpViewModel(carbEntryChange: .edit(originalCarbEntry, editedCarbEntry))

        let manualGlucoseQuantity = LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: 123)

        bolusEntryViewModel.manualGlucoseQuantity = manualGlucoseQuantity
        XCTAssertFalse(bolusEntryViewModel.isBolusRecommended)

        let recommendation = ManualBolusRecommendation(amount: 1.25)
        delegate.recommendationResult = .success(recommendation)
        await bolusEntryViewModel.update()

        XCTAssertTrue(bolusEntryViewModel.isBolusRecommended)
        let recommendedBolus = bolusEntryViewModel.recommendedBolus
        XCTAssertNotNil(recommendedBolus)
        XCTAssertEqual(recommendation.amount, recommendedBolus?.doubleValue(for: .internationalUnit))

        XCTAssertEqual(delegate.carbEntryChangeForBolusRecommendation, .edit(originalCarbEntry, editedCarbEntry))
        XCTAssertEqual(delegate.manualGlucoseSampleForBolusRecommendation?.quantity, manualGlucoseQuantity)

        XCTAssertNil(bolusEntryViewModel.activeNotice)
    }

    // MARK: save data and bolus delivery

    func testDeliverBolusOnlyRecommendationChanged() async throws {
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity

        let success = await bolusEntryViewModel.saveAndDeliver()

        XCTAssertEqual(1.0, delegate.enactedBolusUnits)
        XCTAssertEqual(.manualRecommendationChanged, delegate.enactedBolusActivationType)
        XCTAssertTrue(success)
        XCTAssertTrue(delegate.glucoseSamplesAdded.isEmpty)
        XCTAssertTrue(delegate.carbEntriesAdded.isEmpty)
        XCTAssertEqual(1, delegate.bolusDosingDecisionsAdded.count)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.reason, .normalBolus)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.manualBolusRequested, 1.0)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.1, now)
    }

    func testBolusTooSmall() async throws {
        bolusEntryViewModel.enteredBolus = LoopQuantity(unit: .internationalUnit, doubleValue: 0.01)
        let success = await bolusEntryViewModel.saveAndDeliver()
        XCTAssertEqual(.bolusTooSmall, bolusEntryViewModel.activeAlert)
        XCTAssertNil(delegate.enactedBolusUnits)
        XCTAssertFalse(success)
        XCTAssertEqual(0, delegate.bolusDosingDecisionsAdded.count)
    }


    func testDeliverBolusOnlyRecommendationAccepted() async throws {
        bolusEntryViewModel.recommendedBolus = Self.exampleBolusQuantity
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity

        let success = await bolusEntryViewModel.saveAndDeliver()

        XCTAssertEqual(1.0, delegate.enactedBolusUnits)
        XCTAssertEqual(.manualRecommendationAccepted, delegate.enactedBolusActivationType)
        XCTAssertTrue(success)
        XCTAssertTrue(delegate.glucoseSamplesAdded.isEmpty)
        XCTAssertTrue(delegate.carbEntriesAdded.isEmpty)
        XCTAssertEqual(1, delegate.bolusDosingDecisionsAdded.count)
        XCTAssertEqual(delegate.enactedBolusMetadata, DoseMetadata(origin: .user, device: .phone, decisionId: delegate.bolusDosingDecisionsAdded.first?.0.id))
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.reason, .normalBolus)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.manualBolusRequested, 1.0)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.1, now)
    }

    func testDeliverBolusOnlyNoRecommendation() async throws {
        bolusEntryViewModel.recommendedBolus = nil
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity

        let success = await bolusEntryViewModel.saveAndDeliver()

        XCTAssertEqual(1.0, delegate.enactedBolusUnits)
        XCTAssertEqual(.manualNoRecommendation, delegate.enactedBolusActivationType)
        XCTAssertTrue(success)
        XCTAssertTrue(delegate.glucoseSamplesAdded.isEmpty)
        XCTAssertTrue(delegate.carbEntriesAdded.isEmpty)
        XCTAssertEqual(1, delegate.bolusDosingDecisionsAdded.count)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.reason, .normalBolus)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.manualBolusRequested, 1.0)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.1, now)
    }

    struct MockError: Error {}
    func testDeliverBolusAuthFail() async throws {
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity

        // Mock failed authentication
        bolusEntryViewModel.authenticationHandler = { _ in return false }

        let success = await bolusEntryViewModel.saveAndDeliver()

        XCTAssertNil(delegate.enactedBolusUnits)
        XCTAssertNil(delegate.enactedBolusActivationType)
        XCTAssertFalse(success)
        XCTAssertTrue(delegate.glucoseSamplesAdded.isEmpty)
        XCTAssertTrue(delegate.carbEntriesAdded.isEmpty)
        XCTAssertTrue(delegate.bolusDosingDecisionsAdded.isEmpty)
    }
    
    private func saveAndDeliver(_ bolus: LoopQuantity, file: StaticString = #file, line: UInt = #line) async throws {
        bolusEntryViewModel.enteredBolus = bolus

        self.saveAndDeliverSuccess = await bolusEntryViewModel.saveAndDeliver()
    }
    
    func testSaveManualGlucoseNoBolus() async throws {
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity

        bolusEntryViewModel.enteredBolus = BolusEntryViewModelTests.noBolus

        let saveAndDeliverSuccess = await bolusEntryViewModel.saveAndDeliver()

        let expectedGlucoseSample = NewGlucoseSample(date: now, quantity: Self.exampleManualGlucoseQuantity, condition: nil, trend: nil, trendRate: nil, isDisplayOnly: false, wasUserEntered: true, syncIdentifier: mockUUID)
        
        XCTAssertEqual([expectedGlucoseSample], delegate.glucoseSamplesAdded)

        XCTAssertTrue(delegate.carbEntriesAdded.isEmpty)
        XCTAssertEqual(1, delegate.bolusDosingDecisionsAdded.count)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.reason, .normalBolus)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.manualBolusRequested, 0.0)

        let addedGlucose = delegate.bolusDosingDecisionsAdded.first!.0.manualGlucoseSample
        XCTAssertEqual(addedGlucose?.quantity, Self.exampleManualGlucoseQuantity)
        XCTAssertEqual(addedGlucose?.startDate, now)

        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.1, now)
        XCTAssertNil(delegate.enactedBolusUnits)
        XCTAssertNil(delegate.enactedBolusActivationType)
        XCTAssertTrue(saveAndDeliverSuccess)
    }
    
    func testSaveManualGlucoseNoBolusRunsTheLoop() async throws {
        delegate.loopedAfterManualGlucose = expectation(description: "loop")
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity

        try await saveAndDeliver(BolusEntryViewModelTests.noBolus)

        await fulfillment(of: [delegate.loopedAfterManualGlucose!], timeout: 2)
        XCTAssertEqual([nil], delegate.enactedBolusUnitsWhenLooped)
    }

    func testSaveManualGlucoseAndBolusRunsTheLoopAfterTheBolus() async throws {
        delegate.loopedAfterManualGlucose = expectation(description: "loop")
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity

        try await saveAndDeliver(BolusEntryViewModelTests.exampleBolusQuantity)

        await fulfillment(of: [delegate.loopedAfterManualGlucose!], timeout: 2)
        XCTAssertEqual([1.0], delegate.enactedBolusUnitsWhenLooped)
    }

    func testSaveBolusWithoutManualGlucoseDoesNotRunTheLoop() async throws {
        let looped = expectation(description: "loop")
        looped.isInverted = true
        delegate.loopedAfterManualGlucose = looped

        try await saveAndDeliver(BolusEntryViewModelTests.exampleBolusQuantity)

        await fulfillment(of: [looped], timeout: 0.5)
        XCTAssertTrue(saveAndDeliverSuccess)
    }

    func testSaveCarbGlucoseNoBolus() async throws {
        await setUpViewModel(carbEntryChange: mockCarbEntryEdit)

        delegate.addCarbEntryResult = .success(mockFinalCarbEntry)

        try await saveAndDeliver(BolusEntryViewModelTests.noBolus)

        XCTAssertTrue(delegate.glucoseSamplesAdded.isEmpty)
        XCTAssertTrue(delegate.carbEntriesAdded.isEmpty)
        XCTAssertEqual(1, delegate.carbEntriesReplaced.count)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.reason, .normalBolus)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.originalCarbEntry, mockOriginalCarbEntry)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.carbEntry, mockFinalCarbEntry)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.manualBolusRequested, 0.0)

        XCTAssertEqual(mockOriginalCarbEntry, delegate.carbEntriesReplaced.first?.0)

        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.1, now)
        XCTAssertNil(delegate.enactedBolusUnits)
        XCTAssertNil(delegate.enactedBolusActivationType)
        XCTAssertTrue(saveAndDeliverSuccess)
    }
    
    func testSaveManualGlucoseAndBolus() async throws {
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity

        try await saveAndDeliver(BolusEntryViewModelTests.exampleBolusQuantity)
        
        let expectedGlucoseSample = NewGlucoseSample(date: now, quantity: Self.exampleManualGlucoseQuantity, condition: nil, trend: nil, trendRate: nil, isDisplayOnly: false, wasUserEntered: true, syncIdentifier: mockUUID)
        XCTAssertEqual([expectedGlucoseSample], delegate.glucoseSamplesAdded)
        
        XCTAssertTrue(delegate.carbEntriesAdded.isEmpty)
        XCTAssertEqual(1, delegate.bolusDosingDecisionsAdded.count)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.reason, .normalBolus)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.manualBolusRequested, 1.0)

        let addedGlucose = delegate.bolusDosingDecisionsAdded.first!.0.manualGlucoseSample
        XCTAssertEqual(addedGlucose?.quantity, Self.exampleManualGlucoseQuantity)
        XCTAssertEqual(addedGlucose?.startDate, now)

        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.1, now)
        XCTAssertEqual(1.0, delegate.enactedBolusUnits)
        XCTAssertEqual(.manualRecommendationChanged, delegate.enactedBolusActivationType)
        XCTAssertTrue(saveAndDeliverSuccess)
    }
    
    func testSaveCarbAndBolus() async throws {
        await setUpViewModel(carbEntryChange: mockCarbEntryEdit)

        delegate.addCarbEntryResult = .success(mockFinalCarbEntry)

        try await saveAndDeliver(BolusEntryViewModelTests.exampleBolusQuantity)

        XCTAssertTrue(delegate.glucoseSamplesAdded.isEmpty)
        XCTAssertTrue(delegate.carbEntriesAdded.isEmpty)
        XCTAssertEqual(1, delegate.carbEntriesReplaced.count)
        XCTAssertEqual(mockOriginalCarbEntry, delegate.carbEntriesReplaced.first?.0)
        XCTAssertEqual(mockCarbEntryUpdate, delegate.carbEntriesReplaced.first?.1)
        XCTAssertEqual(1, delegate.bolusDosingDecisionsAdded.count)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.reason, .normalBolus)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.originalCarbEntry, mockOriginalCarbEntry)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.carbEntry, mockFinalCarbEntry)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.manualBolusRequested, 1.0)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.1, now)
        XCTAssertEqual(1.0, delegate.enactedBolusUnits)
        XCTAssertEqual(.manualRecommendationChanged, delegate.enactedBolusActivationType)
        XCTAssertTrue(saveAndDeliverSuccess)
    }
    
    func testSaveNewCarbEntryAndBolus() async throws {
        await setUpViewModel(carbEntryChange: .add(mockPotentialCarbEntry))

        delegate.addCarbEntryResult = .success(mockFinalCarbEntry)

        try await saveAndDeliver(BolusEntryViewModelTests.exampleBolusQuantity)

        XCTAssertEqual([mockPotentialCarbEntry], delegate.carbEntriesAdded)
        XCTAssertTrue(delegate.carbEntriesReplaced.isEmpty)
        XCTAssertNil(delegate.bolusDosingDecisionsAdded.first?.0.originalCarbEntry)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.carbEntry, mockFinalCarbEntry)
        XCTAssertEqual(1.0, delegate.enactedBolusUnits)
        XCTAssertTrue(saveAndDeliverSuccess)
    }

    func testSaveCarbAndBolusClearsSavedPreMealOverride() async throws {
        await setUpViewModel(carbEntryChange: mockCarbEntryEdit)
        // set up user specified pre-meal override
        let newGlucoseTargetRangeSchedule = GlucoseRangeSchedule(unit: .millimolesPerLiter, dailyItems: [
            RepeatingScheduleValue(startTime: TimeInterval(0), value: DoubleRange(minValue: 100, maxValue: 110)),
            RepeatingScheduleValue(startTime: TimeInterval(28800), value: DoubleRange(minValue: 90, maxValue: 100)),
            RepeatingScheduleValue(startTime: TimeInterval(75600), value: DoubleRange(minValue: 100, maxValue: 110))
        ], timeZone: .utcTimeZone)!
        let newSettings = StoredSettings(dosingEnabled: true,
                                       glucoseTargetRangeSchedule: newGlucoseTargetRangeSchedule,
                                       maximumBasalRatePerHour: 1.0,
                                       maximumBolus: 10.0,
                                       suspendThreshold: GlucoseThreshold(unit: .milligramsPerDeciliter, value: 100.0))

        delegate.preMealOverride = Self.examplePreMealOverride
        delegate.scheduleOverride = Self.exampleCustomScheduleOverride
        delegate.settings = newSettings
        bolusEntryViewModel.updateSettings()

        delegate.addCarbEntryResult = .success(mockFinalCarbEntry)

        try await saveAndDeliver(BolusEntryViewModelTests.exampleBolusQuantity)

        XCTAssertTrue(saveAndDeliverSuccess)

        // ... make sure the "restoring" of the saved pre-meal override does not happen
        bolusEntryViewModel = nil
    }

    func testSaveManualGlucoseAndCarbAndBolus() async throws {
        await setUpViewModel(carbEntryChange: mockCarbEntryEdit)
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity

        delegate.addCarbEntryResult = .success(mockFinalCarbEntry)

        try await saveAndDeliver(BolusEntryViewModelTests.exampleBolusQuantity)
        
        let expectedGlucoseSample = NewGlucoseSample(date: now, quantity: Self.exampleManualGlucoseQuantity, condition: nil, trend: nil, trendRate: nil, isDisplayOnly: false, wasUserEntered: true, syncIdentifier: mockUUID)
        XCTAssertEqual([expectedGlucoseSample], delegate.glucoseSamplesAdded)

        XCTAssertTrue(delegate.carbEntriesAdded.isEmpty)
        XCTAssertEqual(1, delegate.carbEntriesReplaced.count)
        XCTAssertEqual(mockOriginalCarbEntry, delegate.carbEntriesReplaced.first?.0)
        XCTAssertEqual(mockCarbEntryUpdate, delegate.carbEntriesReplaced.first?.1)
        XCTAssertEqual(1, delegate.bolusDosingDecisionsAdded.count)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.reason, .normalBolus)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.manualBolusRequested, 1.0)

        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.originalCarbEntry, mockOriginalCarbEntry)
        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.0.carbEntry, mockFinalCarbEntry)

        let addedGlucose = delegate.bolusDosingDecisionsAdded.first!.0.manualGlucoseSample
        XCTAssertEqual(addedGlucose?.quantity, Self.exampleManualGlucoseQuantity)
        XCTAssertEqual(addedGlucose?.startDate, now)

        XCTAssertEqual(delegate.bolusDosingDecisionsAdded.first?.1, now)
        XCTAssertEqual(1.0, delegate.enactedBolusUnits)
        XCTAssertEqual(.manualRecommendationChanged, delegate.enactedBolusActivationType)
        XCTAssertTrue(saveAndDeliverSuccess)
    }
    
    // MARK: Display strings
    
    func testEnteredBolusAmountString() throws {
        XCTAssertEqual("0", bolusEntryViewModel.enteredBolusAmountString)
    }

    func testMaximumBolusAmountString() throws {
        XCTAssertEqual("10", bolusEntryViewModel.maximumBolusAmountString)
    }
    
    func testCarbEntryAmountAndEmojiStringNil() throws {
        XCTAssertNil(bolusEntryViewModel.carbEntryAmountAndEmojiString)
    }
    
    func testCarbEntryAmountAndEmojiString() async throws {
        await setUpViewModel(carbEntryChange: mockCarbEntryEdit)

        XCTAssertEqual("234 g foodType", bolusEntryViewModel.carbEntryAmountAndEmojiString)
    }
    
    func testCarbEntryAmountAndEmojiStringNoFoodType() async throws {
        let potentialCarbEntry = CarbEntryUpdate(quantity: BolusEntryViewModelTests.exampleCarbQuantity, startDate: Self.exampleStartDate, foodType: nil, absorptionTime: 1)
        await setUpViewModel(carbEntryChange: .edit(mockOriginalCarbEntry, potentialCarbEntry))

        XCTAssertEqual("234 g", bolusEntryViewModel.carbEntryAmountAndEmojiString)
    }
    
    func testCarbEntryAmountAndEmojiStringWithEmoji() async throws {
        let potentialCarbEntry = CarbEntryUpdate(quantity: BolusEntryViewModelTests.exampleCarbQuantity, startDate: Self.exampleStartDate, foodType: nil, absorptionTime: 1)
        await setUpViewModel(carbEntryChange: .edit(mockOriginalCarbEntry, potentialCarbEntry), selectedCarbAbsorptionTimeEmoji: "😀")

        XCTAssertEqual("234 g 😀", bolusEntryViewModel.carbEntryAmountAndEmojiString)
    }
    
    func testCarbEntryDateAndAbsorptionTimeStringNil() throws {
        XCTAssertNil(bolusEntryViewModel.carbEntryDateAndAbsorptionTimeString)
    }
    
    func testCarbEntryDateAndAbsorptionTimeString() async throws {
        await setUpViewModel(carbEntryChange: mockCarbEntryEdit)

        XCTAssertEqual("12:00 PM + 0m", bolusEntryViewModel.carbEntryDateAndAbsorptionTimeString)
    }
    
    func testCarbEntryDateAndAbsorptionTimeString2() async throws {
        let potentialCarbEntry = CarbEntryUpdate(quantity: BolusEntryViewModelTests.exampleCarbQuantity, startDate: Self.exampleStartDate, foodType: nil, absorptionTime: nil)
        await setUpViewModel(carbEntryChange: .edit(mockOriginalCarbEntry, potentialCarbEntry))

        XCTAssertEqual("12:00 PM", bolusEntryViewModel.carbEntryDateAndAbsorptionTimeString)
    }

    func testIsManualGlucosePromptVisible() throws {
        XCTAssertFalse(bolusEntryViewModel.isManualGlucosePromptVisible)
        bolusEntryViewModel.activeNotice = .staleGlucoseData
        bolusEntryViewModel.isManualGlucoseEntryEnabled = true
        XCTAssertFalse(bolusEntryViewModel.isManualGlucosePromptVisible)
        bolusEntryViewModel.activeNotice = .staleGlucoseData
        bolusEntryViewModel.isManualGlucoseEntryEnabled = false
        XCTAssertTrue(bolusEntryViewModel.isManualGlucosePromptVisible)
    }
    
    func testIsNoticeVisible() throws {
        XCTAssertFalse(bolusEntryViewModel.isNoticeVisible)
        bolusEntryViewModel.activeNotice = .stalePumpData
        XCTAssertTrue(bolusEntryViewModel.isNoticeVisible)
        bolusEntryViewModel.activeNotice = .staleGlucoseData
        bolusEntryViewModel.isManualGlucoseEntryEnabled = false
        XCTAssertTrue(bolusEntryViewModel.isNoticeVisible)
        bolusEntryViewModel.isManualGlucoseEntryEnabled = true
        XCTAssertFalse(bolusEntryViewModel.isNoticeVisible)
    }
    
    // MARK: action button tests
    
    func testPrimaryButtonDefault() {
        XCTAssertEqual(.actionButton, bolusEntryViewModel.primaryButton)
    }
    
    func testPrimaryButtonBolusEntry() {
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity
        XCTAssertEqual(.actionButton, bolusEntryViewModel.primaryButton)
    }

    func testPrimaryButtonManual() {
        bolusEntryViewModel.activeNotice = .staleGlucoseData
        bolusEntryViewModel.isManualGlucoseEntryEnabled = false
        XCTAssertEqual(.manualGlucoseEntry, bolusEntryViewModel.primaryButton)
    }

    func testPrimaryButtonManualPrompt() {
        bolusEntryViewModel.isManualGlucoseEntryEnabled = true
        XCTAssertEqual(.actionButton, bolusEntryViewModel.primaryButton)
    }

    func testActionButtonDefault() {
        XCTAssertEqual(.enterBolus, bolusEntryViewModel.actionButtonAction)
    }
    
    func testActionButtonManualGlucose() {
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity
        XCTAssertEqual(.saveWithoutBolusing, bolusEntryViewModel.actionButtonAction)
    }
    
    func testActionButtonPotentialCarbEntry() async {
        await setUpViewModel(carbEntryChange: .add(mockPotentialCarbEntry))
        XCTAssertEqual(.saveWithoutBolusing, bolusEntryViewModel.actionButtonAction)
    }
    
    func testActionButtonManualGlucoseAndPotentialCarbEntry() async {
        await setUpViewModel(carbEntryChange: .add(mockPotentialCarbEntry))
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity
        XCTAssertEqual(.saveWithoutBolusing, bolusEntryViewModel.actionButtonAction)
    }
    
    func testActionButtonDeliverOnly() {
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity
        XCTAssertEqual(.deliver, bolusEntryViewModel.actionButtonAction)
    }
    
    func testActionButtonSaveAndDeliverManualGlucose() {
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity
        XCTAssertEqual(.saveAndDeliver, bolusEntryViewModel.actionButtonAction)
    }
    
    func testActionButtonSaveAndDeliverPotentialCarbEntry() async {
        await setUpViewModel(carbEntryChange: .add(mockPotentialCarbEntry))
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity
        XCTAssertEqual(.saveAndDeliver, bolusEntryViewModel.actionButtonAction)
    }

    func testActionButtonSaveAndDeliverBothManualGlucoseAndPotentialCarbEntry() async {
        await setUpViewModel(carbEntryChange: .add(mockPotentialCarbEntry))
        bolusEntryViewModel.manualGlucoseQuantity = Self.exampleManualGlucoseQuantity
        bolusEntryViewModel.enteredBolus = Self.exampleBolusQuantity
        XCTAssertEqual(.saveAndDeliver, bolusEntryViewModel.actionButtonAction)
    }

}


public enum BolusEntryViewTestError: Error {
    case responseUndefined
}

fileprivate class MockBolusEntryViewModelDelegate: BolusEntryViewModelDelegate {
    func insulinModel(for type: LoopKit.InsulinType?) -> InsulinModel {
        return ExponentialInsulinModelPreset.rapidActingAdult
    }

    var settings = StoredSettings(
        dosingEnabled: true,
        glucoseTargetRangeSchedule: BolusEntryViewModelTests.exampleGlucoseRangeSchedule,
        maximumBasalRatePerHour: 3.0,
        maximumBolus: 10.0,
        suspendThreshold: GlucoseThreshold(unit: .internationalUnit, value: 75))
    {
        didSet {
            NotificationCenter.default.post(name: .LoopDataUpdated, object: nil, userInfo: [
                LoopDataManager.LoopUpdateContextKey: LoopUpdateContext.preferences.rawValue
            ])
        }
    }


    var scheduleOverride: LoopKit.TemporaryScheduleOverride?
    
    var preMealOverride: LoopKit.TemporaryScheduleOverride?
    
    var pumpInsulinType: InsulinType?
    
    var mostRecentGlucoseDataDate: Date?
    
    var mostRecentPumpDataDate: Date?

    var loopStateInput = StoredDataAlgorithmInput(
        glucoseHistory: [],
        doses: [],
        carbEntries: [],
        predictionStart: Date(),
        basal: [],
        sensitivityMgdlPerUnit: [],
        carbRatio: [],
        targetMgdl: [],
        suspendThresholdMgdl: nil,
        maxBolus: 3,
        maxBasalRate: 6,
        useIntegralRetrospectiveCorrection: false,
        includePositiveVelocityAndRC: true,
        carbAbsorptionModel: .piecewiseLinear,
        recommendationInsulinModel: LoopAlgorithm.ExponentialInsulinModelPreset.rapidActingAdult,
        recommendationType: .manualBolus,
        automaticBolusApplicationFactor: 0.4
    )

    func fetchData(for baseTime: Date?, presumePresetEndingNow: Bool, ensureDosingCoverageStart: Date?, ensureCarbCoverageStart: Date?, projectOngoingDoses: Bool) async throws -> StoredDataAlgorithmInput {
        loopStateInput.predictionStart = baseTime ?? Date()
        return loopStateInput
    }
    
    func effectiveGlucoseTargetRangeSchedule(presumingMealEntry: Bool) -> GlucoseRangeSchedule? {
        return nil
    }
    
    func insulinActivityDuration(for type: InsulinType?) -> TimeInterval {
        return InsulinMath.defaultInsulinActivityDuration
    }
    
    var carbEntriesAdded = [NewCarbEntry]()
    var carbEntriesReplaced = [(StoredCarbEntry, CarbEntryUpdate)]()
    var addCarbEntryResult: Result<StoredCarbEntry,Error> = .failure(BolusEntryViewTestError.responseUndefined)
    func addCarbEntry(_ carbEntry: NewCarbEntry) async throws -> StoredCarbEntry {
        carbEntriesAdded.append(carbEntry)
        return try addCarbEntryResult.get()
    }

    func replaceCarbEntry(_ oldEntry: StoredCarbEntry, with update: CarbEntryUpdate) async throws -> StoredCarbEntry {
        carbEntriesReplaced.append((oldEntry, update))
        switch addCarbEntryResult {
        case .success(let success):
            return success
        case .failure(let failure):
            throw failure
        }
    }

    var glucoseSamplesAdded = [NewGlucoseSample]()
    var saveGlucoseError: Error?
    func saveGlucose(sample: NewGlucoseSample) async throws -> StoredGlucoseSample {
        glucoseSamplesAdded.append(sample)
        if let saveGlucoseError {
            throw saveGlucoseError
        } else {
            return sample.asStoredGlucoseSample
        }
    }
    
    var bolusDosingDecisionsAdded = [(BolusDosingDecision, Date)]()
    func storeManualBolusDosingDecision(_ bolusDosingDecision: BolusDosingDecision, withDate date: Date) async {
        bolusDosingDecisionsAdded.append((bolusDosingDecision, date))
    }
    
    var enactedBolusUnits: Double?
    var enactedBolusActivationType: BolusActivationType?
    var enactedBolusMetadata: DoseMetadata?
    func enactBolus(units: Double, metadata: DoseMetadata, activationType: BolusActivationType) async throws {
        enactedBolusUnits = units
        enactedBolusActivationType = activationType
        enactedBolusMetadata = metadata
    }

    var enactedBolusUnitsWhenLooped = [Double?]()
    var loopedAfterManualGlucose: XCTestExpectation?
    func loopAfterManualGlucose() async {
        enactedBolusUnitsWhenLooped.append(enactedBolusUnits)
        loopedAfterManualGlucose?.fulfill()
    }

    var activeInsulin: InsulinValue?

    var activeCarbs: CarbValue?

    var prediction: [PredictedGlucoseValue] = []
    /// What a prediction with no dose returns, when it should differ from `prediction`.
    var predictionWithoutDose: [PredictedGlucoseValue]?
    private(set) var predictedDoses: [Double] = []
    var lastGeneratePredictionInput: StoredDataAlgorithmInput?


    func generatePrediction(
        carbEntryChange: CarbEntryChange?,
        potentialDose: SimpleInsulinDose?,
        manualGlucose: NewGlucoseSample?
    ) async throws -> (historicGlucose: [StoredGlucoseSample], predictedGlucose: [PredictedGlucoseValue]) {
        predictedDoses.append(potentialDose?.volume ?? 0)
        if potentialDose == nil, let predictionWithoutDose {
            return (historicGlucose: loopStateInput.glucoseHistory, predictedGlucose: predictionWithoutDose)
        }
        return (historicGlucose: loopStateInput.glucoseHistory, predictedGlucose: prediction)
    }

    var recommendationResult: Result<ManualBolusRecommendation?, Error> = .success(nil)

    /// Runs while a recommendation is being worked out, for what can change meanwhile.
    var duringRecommendation: (@MainActor () async -> Void)?
    var manualGlucoseSampleForBolusRecommendation: NewGlucoseSample?
    var carbEntryChangeForBolusRecommendation: CarbEntryChange?

    func recommendManualBolus(
        manualGlucoseSample: NewGlucoseSample?,
        carbEntryChange: CarbEntryChange?,
        truncatingActiveOverride: Bool
    ) async throws -> ManualBolusRecommendation? {

        manualGlucoseSampleForBolusRecommendation = manualGlucoseSample
        carbEntryChangeForBolusRecommendation = carbEntryChange
        await duringRecommendation?()

        switch recommendationResult {
        case .success(let recommendation):
            return recommendation
        case .failure(let error):
            throw error
        }
    }
}

fileprivate struct MockInsulinModel: InsulinModel {
    func percentEffectRemaining(at time: TimeInterval) -> Double { 0 }
    var effectDuration: TimeInterval = 0
    var delay: TimeInterval = 0
    var debugDescription: String = ""
}

fileprivate struct MockGlucoseValue: GlucoseValue {
    var quantity: LoopQuantity
    var startDate: Date
}

fileprivate extension TimeInterval {
    static func milliseconds(_ milliseconds: Double) -> TimeInterval {
        return milliseconds / 1000
    }
}

extension BolusDosingDecision: @retroactive Equatable {
    init(for reason: Reason, originalCarbEntry: StoredCarbEntry? = nil, carbEntry: StoredCarbEntry? = nil, manualGlucoseSample: StoredGlucoseSample? = nil, manualBolusRequested: Double? = nil) {
        self.init(for: reason)
        self.originalCarbEntry = originalCarbEntry
        self.carbEntry = carbEntry
        self.manualGlucoseSample = manualGlucoseSample
        self.manualBolusRequested = manualBolusRequested
    }

    public static func ==(lhs: BolusDosingDecision, rhs: BolusDosingDecision) -> Bool {
        return lhs.originalCarbEntry == rhs.originalCarbEntry &&
            lhs.carbEntry == rhs.carbEntry &&
            lhs.manualGlucoseSample == rhs.manualGlucoseSample &&
            lhs.insulinOnBoard == rhs.insulinOnBoard &&
            lhs.carbsOnBoard == rhs.carbsOnBoard &&
            lhs.glucoseTargetRangeSchedule == rhs.glucoseTargetRangeSchedule &&
            lhs.predictedGlucose == rhs.predictedGlucose &&
            lhs.manualBolusRecommendation == rhs.manualBolusRecommendation &&
            lhs.manualBolusRequested == rhs.manualBolusRequested
    }
}

extension ManualBolusRecommendationWithDate: @retroactive Equatable {
    public static func == (lhs: ManualBolusRecommendationWithDate, rhs: ManualBolusRecommendationWithDate) -> Bool {
        return lhs.recommendation == rhs.recommendation && lhs.date == rhs.date
    }
}

extension CarbEntryUpdate {
    static func mock(_ grams: Double, at date: Date) -> CarbEntryUpdate {
        CarbEntryUpdate(
            quantity: .init(unit: .gram, doubleValue: grams),
            startDate: date,
            foodType: nil,
            absorptionTime: nil
        )
    }
}

extension StoredCarbEntry {
    static func mock(_ grams: Double, at date: Date) -> StoredCarbEntry {
        StoredCarbEntry(startDate: date, quantity: .init(unit: .gram, doubleValue: grams))
    }
}

extension StoredGlucoseSample {
    static func mock(_ value: Double, at date: Date) -> StoredGlucoseSample {
        StoredGlucoseSample(startDate: date, quantity: .glucose(value: value))
    }
}
