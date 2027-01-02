//
//  InsulinScreenTests.swift
//  LoopTests
//
//  Copyright © 2027 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopAlgorithm
import LoopKit
@testable import LoopCore
@testable import Loop

final class InsulinScreenTests: XCTestCase {
    private let noon = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ minutes: Double) -> Date { noon.addingTimeInterval(.minutes(minutes)) }

    // MARK: Active insulin

    private func curve(_ values: [(minutes: Double, units: Double)], current: Double? = nil) -> ActiveInsulinCurve {
        ActiveInsulinCurve(timeline: values.map { TimedValue(date: at($0.minutes), value: $0.units) }, current: current, now: noon)
    }

    func testActiveInsulinRunsOut() {
        let curve = curve([(-60, 1), (0, 4), (60, 3), (120, 2), (180, 0.6), (240, 0.04), (300, 0)])
        XCTAssertEqual(curve.current, 4)
        XCTAssertEqual(curve.halfGoneBy, at(120))
        XCTAssertEqual(curve.goneBy, at(240))
    }

    func testTheCurvePassesThroughTheAmountShown() {
        // A bolus given since the last five-minute value.
        let curve = curve([(-7, 1), (-2, 0.9), (3, 2.4), (60, 1.2), (120, 0)], current: 2.5)
        XCTAssertEqual(curve.values.map(\.value), [1, 0.9, 2.5, 2.4, 1.2, 0])
        XCTAssertEqual(curve.halfGoneBy, at(60))
    }

    func testADoseLoggedForLaterKeepsInsulinFromBeingCalledGone() {
        let curve = curve([(0, 1), (60, 0.02), (120, 0), (180, 2), (240, 1), (300, 0.03), (360, 0)])
        XCTAssertEqual(curve.goneBy, at(300))
        XCTAssertEqual(curve.halfGoneBy, at(300))
    }

    func testAShortfallEvensOut() {
        let curve = curve([(0, -0.8), (60, -0.3), (120, -0.02), (180, 0)])
        XCTAssertEqual(curve.goneBy, at(120))
        XCTAssertNil(curve.halfGoneBy)
    }

    func testNoTimeIsGivenWhenThereIsNothingToRunOutOrNoEndInSight() {
        XCTAssertNil(curve([(0, 0.03), (60, 0)]).goneBy)
        // Suspended, so the shortfall keeps growing.
        XCTAssertNil(curve([(0, -0.3), (60, -0.6), (120, -0.9)]).goneBy)
        XCTAssertNil(curve([]).goneBy)
    }

    // MARK: The log

    private func basal(_ minutes: Double, _ rate: Double, automatic: Bool? = true, type: DoseType = .tempBasal) -> DoseEntry {
        DoseEntry(type: type, startDate: at(minutes), endDate: at(minutes + 5), value: rate, unit: .unitsPerHour, syncIdentifier: "basal\(minutes)", automatic: automatic)
    }

    private func bolusEvent(_ minutes: Double, _ kind: InsulinDeliveryLogEvent.EventType.PumpEventType.BolusEventType) -> InsulinDeliveryLogEvent {
        let units = LoopQuantity(unit: .internationalUnit, doubleValue: 1)
        let dose = DoseEntry(type: .bolus, startDate: at(minutes), value: 1, unit: .units, syncIdentifier: "bolus\(minutes)")
        return InsulinDeliveryLogEvent(id: "bolus\(minutes)", type: .pumpEvent(.bolus(kind, programmedAmount: units, deliveryAmount: units), dose), date: at(minutes))
    }

    /// "b3" for three basal doses in one row, "e" for an event.
    private func shape(_ rows: [InsulinLogRow]) -> [String] {
        rows.map { row in
            switch row {
            case .basal(let doses): return "b\(doses.count)"
            case .event(let event): return event.isAutomaticBolus ? "auto" : "own"
            }
        }
    }

    func testBasalFoldsAcrossAutomaticBolusesButNotTheirOwn() {
        let doses = [0, 5, 10, 20, 25].map { basal($0, $0 / 10) }
        let events = [bolusEvent(3, .automated), bolusEvent(7, .automated), bolusEvent(15, .correction(recommendedAmount: nil))]
        let rows = InsulinLogRow.rows(doses: doses, events: events)
        XCTAssertEqual(shape(rows), ["b2", "own", "b3", "auto", "auto"])
        XCTAssertEqual(rows.map(\.date), [at(25), at(15), at(10), at(7), at(3)])
    }

    func testEveryBolusAndEveryBasalDoseIsInTheLog() {
        let doses = (0..<20).map { basal(Double($0) * 5, 1, type: $0 % 2 == 0 ? .basal : .tempBasal) }
        let events = (0..<20).map { bolusEvent(Double($0) * 5 + 1, $0 % 7 == 0 ? .external : .automated) }
        let rows = InsulinLogRow.rows(doses: doses, events: events)
        let basalCount = rows.reduce(0) { if case .basal(let doses) = $1 { return $0 + doses.count } else { return $0 } }
        XCTAssertEqual(basalCount, 20)
        XCTAssertEqual(rows.filter { if case .event = $0 { return true } else { return false } }.count, 20)
    }

    func testATempBasalSetByHandKeepsItsOwnRow() {
        let manual = basal(10, 2, automatic: false)
        let event = InsulinDeliveryLogEvent(id: "manual", type: .pumpEvent(.basal(.manualTempBasal(endDate: manual.endDate), rate: LoopQuantity(unit: .internationalUnitsPerHour, doubleValue: 2)), manual), date: manual.startDate)
        let rows = InsulinLogRow.rows(doses: [basal(0, 1), basal(5, 1), manual, basal(15, 1)], events: [event])
        XCTAssertEqual(shape(rows), ["b1", "own", "b2"])
    }

    // MARK: Units

    func testUnitsGivenCountOnlyWhatHasRunInTheInterval() {
        let hour = DoseEntry(type: .tempBasal, startDate: at(-30), endDate: at(30), value: 2, unit: .unitsPerHour, automatic: true)
        let always = DateInterval(start: .distantPast, end: .distantFuture)
        XCTAssertEqual(hour.unitsGiven(in: always, by: at(0)), 1, accuracy: 0.001)
        XCTAssertEqual(hour.unitsGiven(in: always, by: at(60)), 2, accuracy: 0.001)
        XCTAssertEqual(hour.unitsGiven(in: DateInterval(start: at(0), end: at(60)), by: at(60)), 1, accuracy: 0.001)
        XCTAssertEqual(hour.unitsGiven(in: always, by: at(-60)), 0)
        let stopped = DoseEntry(type: .bolus, startDate: at(0), value: 3, unit: .units, deliveredUnits: 1.2)
        XCTAssertEqual(stopped.unitsGiven(in: always, by: at(0)), 1.2)
    }

    // MARK: What basal is doing

    private func basalNow(_ state: InsulinDeliveryOverview.State, hasPump: Bool = true, rate: Double? = 1, tempBasal: DoseEntry? = nil) -> BasalNow {
        BasalNow(state: state, hasPump: hasPump, rate: rate, plan: 1, tempBasal: tempBasal, now: noon)
    }

    func testBasalNow() {
        XCTAssertEqual(basalNow(.error(status: .noDelivery), hasPump: false), .noPump)
        XCTAssertEqual(basalNow(.automationOn(basalStatus: .decreased, preset: nil), rate: 0), .stopped)
        XCTAssertEqual(basalNow(.automationOn(basalStatus: .decreased, preset: nil), rate: 0.5), .lowered)
        XCTAssertEqual(basalNow(.automationOn(basalStatus: .increased, preset: nil), rate: 2), .raised)
        // Increased by an automatic bolus alone.
        XCTAssertEqual(basalNow(.automationOn(basalStatus: .increased, preset: nil), rate: 1), .scheduled)
        XCTAssertEqual(basalNow(.automationOff), .scheduled)
    }

    func testASuspendOrAFaultComesBeforeATempBasalSetByHand() {
        let manual = basal(-5, 2, automatic: false)
        let running = DoseEntry(type: .tempBasal, startDate: manual.startDate, endDate: at(30), value: 2, unit: .unitsPerHour, automatic: false)
        XCTAssertEqual(basalNow(.automationOff, tempBasal: running), .setByHand(until: at(30)))
        XCTAssertEqual(basalNow(.error(status: .suspended), tempBasal: running), .suspended)
        XCTAssertEqual(basalNow(.error(status: .noDelivery), tempBasal: running), .noDelivery)
        // One that has ended no longer counts.
        XCTAssertEqual(basalNow(.automationOff, tempBasal: manual), .scheduled)
    }

    // MARK: Deleting

    func testARunningDoseCantBeDeletedAndALoggedOneCan() {
        var logged = DoseEntry(type: .bolus, startDate: Date(), value: 2, unit: .units, manuallyEntered: true)
        XCTAssertTrue(DoseDeletion(dose: logged).isAllowed)
        logged.isMutable = true
        XCTAssertFalse(DoseDeletion(dose: logged).isAllowed)
        XCTAssertFalse(DoseDeletion(dose: DoseEntry(suspendDate: Date())).isAllowed)
    }

    func testDeletingAPumpDoseWarnsOnlyWhileItIsActive() {
        let recent = DoseEntry(type: .bolus, startDate: Date().addingTimeInterval(.hours(-1)), value: 2, unit: .units, automatic: false)
        let old = DoseEntry(type: .bolus, startDate: Date().addingTimeInterval(.hours(-7)), value: 2, unit: .units, automatic: false)
        XCTAssertNotNil(DoseDeletion(dose: recent).confirmationMessage)
        XCTAssertNil(DoseDeletion(dose: old).confirmationMessage)
    }

    func testABolusIsOnlyCountedAsGivenOnceConfirmed() {
        func bolus(delivered: Double?, isMutable: Bool) -> DoseEntry {
            DoseEntry(type: .bolus, startDate: noon, endDate: at(3), value: 2, unit: .units, deliveredUnits: delivered, isMutable: isMutable)
        }
        XCTAssertNil(bolus(delivered: nil, isMutable: true).confirmedUnits)
        XCTAssertEqual(bolus(delivered: 0.6, isMutable: true).confirmedUnits, 0.6)
        XCTAssertEqual(bolus(delivered: nil, isMutable: false).confirmedUnits, 2)

        let day = DateInterval(start: at(-60), end: at(600))
        let logged = DoseEntry(type: .bolus, startDate: at(120), value: 4, unit: .units, manuallyEntered: true)
        let doses = [bolus(delivered: nil, isMutable: true), bolus(delivered: 0.6, isMutable: true), logged]
        let split = InsulinSplit(basal: 1, boluses: doses.compactMap { BolusEvent(dose: $0, in: day) }, now: at(1))
        XCTAssertEqual(split.total, 1.6, accuracy: 0.001, "Only what has been taken and confirmed")
        XCTAssertEqual(split.unconfirmedBolus, 2, accuracy: 0.001)
        let finished = InsulinSplit(basal: 1, boluses: doses.compactMap { BolusEvent(dose: $0, in: day) }, now: at(4))
        XCTAssertEqual(finished.total, 3.6, accuracy: 0.001, "A bolus that should have finished is never missing")
        XCTAssertEqual(finished.unconfirmedBolus, 0)
    }

    // MARK: Logging a dose

    @MainActor
    func testADoseBeingLoggedCountsOnlyWhatIsStillWorking() async throws {
        let delegate = LogDoseDelegate()
        let viewModel = ManualEntryDoseViewModel(delegate: delegate, now: { self.noon }, debounceIntervalMilliseconds: 0)

        func stillActive(takenAt minutes: Double) async throws -> Double {
            viewModel.selectedDoseDate = at(minutes)
            viewModel.enteredBolus = LoopQuantity(unit: .internationalUnit, doubleValue: 2)
            // The date is debounced for 400 ms.
            try await Task.sleep(nanoseconds: NSEC_PER_SEC)
            let dose = try XCTUnwrap(viewModel.predictedDose)
            XCTAssertEqual(dose.units, 2)
            return dose.stillActive(at: noon)
        }

        let later = try await stillActive(takenAt: 60)
        XCTAssertEqual(later, 0, "A dose for later isn't working yet")
        let twoHoursAgo = try await stillActive(takenAt: -120)
        XCTAssertEqual(twoHoursAgo, 2 * ExponentialInsulinModelPreset.rapidActingAdult.percentEffectRemaining(at: .hours(2)), accuracy: 0.001)
        XCTAssertLessThan(twoHoursAgo, 2)
    }
}

@MainActor
private final class LogDoseDelegate: ManualDoseViewModelDelegate {
    var algorithmDisplayState = AlgorithmDisplayState()
    var pumpInsulinType: InsulinType?
    var settings = StoredSettings()
    var scheduleOverride: TemporaryScheduleOverride?

    func addManuallyEnteredDose(startDate: Date, units: Double, insulinType: InsulinType?) async {}
    func insulinModel(for type: InsulinType?) -> InsulinModel { ExponentialInsulinModelPreset.rapidActingAdult }
}
