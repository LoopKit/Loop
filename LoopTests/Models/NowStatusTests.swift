//
//  NowStatusTests.swift
//  LoopTests
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import LoopCore
import LoopKit
import XCTest
@testable import Loop

@MainActor
final class NowStatusTests: XCTestCase {

    // MARK: Bolus

    func testBolusProgressSplitsWhatWentInFromWhatIsLeft() {
        let progress = BolusProgress(delivered: 0.3, programmed: 1.2, automatic: false)
        XCTAssertEqual(progress.fraction, 0.25, accuracy: 0.0001)
        XCTAssertEqual(progress.remaining!, 0.9, accuracy: 0.0001)
    }

    func testBolusProgressNeverRunsPastTheWholeBolus() {
        let progress = BolusProgress(delivered: 1.25, programmed: 1.2, automatic: false)
        XCTAssertEqual(progress.fraction, 1)
        XCTAssertEqual(progress.remaining, 0)
    }

    func testBolusProgressClaimsNothingUntilThePumpReports() {
        let progress = BolusProgress(delivered: nil, programmed: 1.2, automatic: false)
        XCTAssertEqual(progress.fraction, 0)
        XCTAssertNil(progress.remaining)
    }

    // MARK: Telling boluses apart

    private func bolus(_ units: Double, startingAt start: Date, doseId: UUID? = nil, syncIdentifier: String? = nil) -> DoseEntry {
        DoseEntry(type: .bolus, startDate: start, value: units, unit: .units, doseId: doseId, syncIdentifier: syncIdentifier)
    }

    func testTheSameBolusIsRecognisedAsItsAmountsChange() {
        let start = Date(), id = UUID()
        var later = bolus(2, startingAt: start, doseId: id)
        later.deliveredUnits = 0.8
        XCTAssertTrue(later.isSameDelivery(as: bolus(2, startingAt: start, doseId: id)))
        XCTAssertTrue(bolus(2, startingAt: start, syncIdentifier: "a").isSameDelivery(as: bolus(2, startingAt: start, syncIdentifier: "a")))
        XCTAssertTrue(bolus(2, startingAt: start).isSameDelivery(as: bolus(2, startingAt: start)))
    }

    func testTheNextBolusIsNotTakenForTheLast() {
        let start = Date()
        // Omnipod gives a dose ID and no sync identifier, so two boluses both have nil for the latter.
        XCTAssertFalse(bolus(2, startingAt: start, doseId: UUID()).isSameDelivery(as: bolus(2, startingAt: start, doseId: UUID())))
        XCTAssertFalse(bolus(2, startingAt: start, syncIdentifier: "a").isSameDelivery(as: bolus(2, startingAt: start, syncIdentifier: "b")))
        XCTAssertFalse(bolus(0.1, startingAt: start).isSameDelivery(as: bolus(0.1, startingAt: start.addingTimeInterval(4))))
    }

    func testAnUpdateAboutTheBolusBeingStoppedDoesNotBringStopBack() {
        let stopping = bolus(2, startingAt: Date(), doseId: UUID()), next = bolus(1, startingAt: Date(), doseId: UUID())
        typealias State = PumpManagerStatus.BolusState
        XCTAssertEqual(State.inProgress(stopping).whileCanceling(stopping, waitsForAnswer: true), .canceling)
        XCTAssertEqual(State.inProgress(next).whileCanceling(stopping, waitsForAnswer: true), .inProgress(next))
        XCTAssertEqual(State.noBolus.whileCanceling(stopping, waitsForAnswer: true), .canceling)
        XCTAssertEqual(State.noBolus.whileCanceling(stopping, waitsForAnswer: false), .noBolus)
    }

    func testCarbsKeepTheTenthTheyWereEnteredWith() {
        XCTAssertEqual(LoopFormat.enteredGrams(0.4), "\(LoopFormat.number(0.4, decimals: 1)) g")
        XCTAssertEqual(LoopFormat.enteredGrams(60), "60 g")
    }

    // MARK: Alarms

    func testAlarmsOffOutranksMute() {
        XCTAssertEqual(NowAlarms(permissions: .alarmsDisabled, mutedUntil: "16:30"), .off(.alarmsDisabled))
        XCTAssertEqual(NowAlarms(permissions: .criticalAlertsDisabled, mutedUntil: "16:30"), .off(.criticalAlertsDisabled))
    }

    func testMuteShowsWhenAlarmsAreOn() {
        XCTAssertEqual(NowAlarms(permissions: .none, mutedUntil: "16:30"), .muted(until: "16:30"))
        XCTAssertNil(NowAlarms(permissions: .none, mutedUntil: nil))
    }

    // MARK: Sensor limits

    func testOnlyReadingsOutsideTheSensorsRangeLoseTheirNumber() {
        XCTAssertEqual(NowModel.SensorLimit(.belowRange), .low)
        XCTAssertEqual(NowModel.SensorLimit(.aboveRange), .high)
        for category in [GlucoseRangeCategory.urgentLow, .low, .normal, .high] {
            XCTAssertNil(NowModel.SensorLimit(category))
        }
        XCTAssertNil(NowModel.SensorLimit(nil))
    }

    func testSensorLimitsUseTheClassicHUDsWords() {
        XCTAssertEqual(NowModel.SensorLimit.low.text, "LOW")
        XCTAssertEqual(NowModel.SensorLimit.high.text, "HIGH")
    }

    // MARK: Reservoir

    func testReservoirShowsOnlyWhenMeasuredAndLow() {
        XCTAssertEqual(NowModel.lowReservoir(.measured(units: 20)), 20)
        XCTAssertEqual(NowModel.lowReservoir(.measured(units: 0)), 0)
        XCTAssertNil(NowModel.lowReservoir(.measured(units: 21)))
        XCTAssertNil(NowModel.lowReservoir(.aboveThreshold(units: 50)))
        XCTAssertNil(NowModel.lowReservoir(nil))
    }

    // MARK: Preset

    func testPresetRowSaysWhenThePresetEnds() {
        let now = Date()
        let end = now.addingTimeInterval(3600)
        XCTAssertEqual(ActivePresetRow.timing(of: preset(.custom, start: now.addingTimeInterval(-60), duration: .finite(3660)), now: now),
                       "on until \(LoopFormat.time(end))")
        XCTAssertEqual(ActivePresetRow.timing(of: preset(.custom, start: now.addingTimeInterval(-60), duration: .indefinite), now: now),
                       "on until turned off")
        XCTAssertEqual(ActivePresetRow.timing(of: preset(.preMeal, start: now.addingTimeInterval(-60), duration: .finite(3660)), now: now),
                       "on until carbs added")
    }

    func testPresetRowSaysWhenAPresetThatHasNotBegunStarts() {
        let now = Date()
        let start = now.addingTimeInterval(1800)
        XCTAssertEqual(ActivePresetRow.timing(of: preset(.custom, start: start, duration: .indefinite), now: now),
                       "starting at \(LoopFormat.time(start))")
    }

    private func preset(_ context: TemporaryScheduleOverride.Context, start: Date, duration: TemporaryScheduleOverride.Duration) -> TemporaryScheduleOverride {
        TemporaryScheduleOverride(context: context, settings: TemporaryPresetSettings(unit: .milligramsPerDeciliter, targetRange: nil, insulinNeedsScaleFactor: 0.8),
                                  startDate: start, duration: duration, enactTrigger: .local, syncIdentifier: UUID())
    }

    // MARK: Loop error

    func testLoopProblemKeepsTheErrorsWordsAndAdvice() {
        struct Failure: LocalizedError {
            let errorDescription: String? = "Pump didn't answer"
            let failureReason: String? = "It is out of range"
            let recoverySuggestion: String? = "Move closer and try again"
        }
        let problem = LoopProblem(Failure())
        XCTAssertEqual(problem.summary, "Pump didn't answer")
        XCTAssertEqual(problem.advice, "It is out of range\nMove closer and try again")
    }

    func testLoopProblemHasNoAdviceWhenTheErrorGivesNone() {
        let problem = LoopProblem(LoopError.pumpSuspended)
        XCTAssertEqual(problem.summary, LoopError.pumpSuspended.errorDescription)
        XCTAssertNil(problem.advice)
    }
}
