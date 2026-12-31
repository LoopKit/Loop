//
//  WristOverrideRecordTests.swift
//  WatchAppTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//
//  An override set on the wrist during a loan is journaled, so it reaches the phone at hand-back.
//

import XCTest
import LoopKit
import LoopCore
import LoopAlgorithm
@testable import WatchApp

@MainActor
final class WristOverrideRecordTests: XCTestCase {

    private var defaults: UserDefaults!
    private var dir: URL!

    override func setUp() async throws {
        try await super.setUp()
        defaults = UserDefaults(suiteName: "WristOverrideRecordTests-\(UUID().uuidString)")!
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func override() -> TemporaryScheduleOverride {
        TemporaryScheduleOverride(context: .custom,
                                  settings: TemporaryPresetSettings(unit: .milligramsPerDeciliter, targetRange: nil,
                                                                    insulinNeedsScaleFactor: 0.5),
                                  startDate: Date(), duration: .indefinite, enactTrigger: .local, syncIdentifier: UUID())
    }

    private func liveLoan() async throws -> PodLoanWatchController {
        let controller = await makeController()
        controller.send = { _ in }
        try controller.journal.begin(epoch: 5)
        await controller.onMain {
            controller.epoch = 5
            controller.phase = .active
        }
        return controller
    }

    func testAWristOverrideIsDosedAndJournaled() async throws {
        let controller = try await liveLoan()
        let set = override()

        controller.applyWristOverride(set)
        await controller.onMain { }

        XCTAssertEqual(controller.loopManager.scheduleOverride?.syncIdentifier, set.syncIdentifier, "the wrist doses under it")
        let records = controller.journal.unackedEvents().map(\.record)
        XCTAssertEqual(records.map(\.kind), [.overrideChange], "the journal carries it to the phone")
        XCTAssertFalse(records.first?.overrideChangeIsClear ?? true)
    }

    /// While the loan is live the screens are handed the override the loop doses with, none included;
    /// once it ends, nothing, so they show the phone's again.
    func testTheScreensFollowTheLoopsOverrideWhileTheLoanIsLive() async throws {
        let controller = await makeController()
        var published: [TemporaryScheduleOverride??] = []
        controller.publishOverride = { published.append($0) }
        controller.send = { _ in }
        try controller.journal.begin(epoch: 5)
        await controller.onMain {
            controller.epoch = 5
            controller.phase = .active
        }
        guard case .some(.none)? = published.last else { return XCTFail("a live loan with no override hands the screens none, not the phone's") }

        let set = override()
        controller.applyWristOverride(set)
        guard case .some(let shown)? = published.last else { return XCTFail("nothing handed to the screens") }
        XCTAssertEqual(shown?.syncIdentifier, set.syncIdentifier, "the screens show the one the loop doses with")

        await controller.onMain { controller.phase = .idle }
        guard case .none? = published.last else { return XCTFail("after the loan the screens show the phone's") }
    }

    func testClearingOnTheWristIsJournaledToo() async throws {
        let controller = try await liveLoan()

        controller.applyWristOverride(nil)
        await controller.onMain { }

        let records = controller.journal.unackedEvents().map(\.record)
        XCTAssertEqual(records.map(\.kind), [.overrideChange])
        XCTAssertTrue(records.first?.overrideChangeIsClear ?? false)
    }

    // MARK: - Pre-meal, ended where stock ends it

    private func preMeal() -> TemporaryScheduleOverride {
        TemporaryScheduleOverride(context: .preMeal,
                                  settings: TemporaryPresetSettings(unit: .milligramsPerDeciliter,
                                                                    targetRange: DoubleRange(minValue: 80, maxValue: 80)),
                                  startDate: Date().addingTimeInterval(-600), duration: .finite(3600),
                                  enactTrigger: .local, syncIdentifier: UUID())
    }

    private func meal() -> NewCarbEntry {
        NewCarbEntry(syncIdentifier: UUID().uuidString, quantity: LoopQuantity(unit: .gram, doubleValue: 30), startDate: Date(), foodType: nil,
                     absorptionTime: .hours(3))
    }

    private func saveCarbs(_ controller: PodLoanWatchController) async {
        let saved = expectation(description: "saved")
        controller.loanDidRecordCarbs(meal()) { _ in saved.fulfill() }
        await fulfillment(of: [saved], timeout: 10)
        await controller.onMain { }
    }

    /// Stock `LoopDataManager.addCarbEntry`: saving carbs ends a pre-meal preset, and the wrist's
    /// clear is journaled for the phone.
    func testSavingCarbsOnTheWristEndsPreMeal() async throws {
        let controller = try await liveLoan()
        controller.applyWristOverride(preMeal())
        await controller.onMain { }

        await saveCarbs(controller)

        XCTAssertNil(controller.loopManager.scheduleOverride, "pre-meal ended")
        let overrides = controller.journal.unackedEvents().map(\.record).filter { $0.kind == .overrideChange }
        XCTAssertEqual(overrides.count, 2, "set, then cleared")
        XCTAssertTrue(overrides.last?.overrideChangeIsClear ?? false, "the phone is told")
    }

    /// Any other preset stays, as in stock.
    func testSavingCarbsLeavesAnotherPresetRunning() async throws {
        let controller = try await liveLoan()
        let set = override()
        controller.applyWristOverride(set)
        await controller.onMain { }

        await saveCarbs(controller)

        XCTAssertEqual(controller.loopManager.scheduleOverride?.syncIdentifier, set.syncIdentifier)
    }

    /// Stock ends pre-meal when automatic dosing is turned off: the wrist, when its loop is opened.
    func testOpeningTheLoopOnTheWristEndsPreMeal() async throws {
        let controller = try await liveLoan()
        let loop = controller.loopManager
        loop.onLoopOpened = { [weak controller] in controller?.endPreMealOverride(reason: "test") }
        loop.setClosedLoopEnabled(true, reason: "test")
        controller.applyWristOverride(preMeal())
        await controller.onMain { }

        loop.setClosedLoopEnabled(true, reason: "test")
        XCTAssertNotNil(loop.scheduleOverride, "closing it again changes nothing")

        loop.setClosedLoopEnabled(false, reason: "test")
        await loop.laneSettled()
        await controller.onMain { }

        XCTAssertNil(loop.scheduleOverride, "pre-meal ended")
        let overrides = controller.journal.unackedEvents().map(\.record).filter { $0.kind == .overrideChange }
        XCTAssertTrue(overrides.last?.overrideChangeIsClear ?? false, "the phone is told")
    }

    private func makeController() async -> PodLoanWatchController {
        let cacheStore = PersistenceController(directoryURL: dir.appendingPathComponent("cache"))
        let doseStore = await DoseStore(healthKitSampleStore: nil, cacheStore: cacheStore,
                                        longestEffectDuration: ExponentialInsulinModelPreset.rapidActingAdult.effectDuration,
                                        provenanceIdentifier: "WristOverrideRecordTests")
        let glucoseStore = await GlucoseStore(healthKitSampleStore: nil, cacheStore: cacheStore,
                                              cacheLength: 4 * 60 * 60, provenanceIdentifier: "WristOverrideRecordTests")
        let carbStore = CarbStore(healthKitSampleStore: nil, cacheStore: cacheStore,
                                  cacheLength: 24 * 60 * 60, provenanceIdentifier: "WristOverrideRecordTests")
        let manager = WatchLoopManager(doseStore: doseStore, glucoseStore: glucoseStore, carbStore: carbStore,
                                       defaults: defaults, stateDirectory: dir)
        return PodLoanWatchController(loopManager: manager, journal: LoanEventJournal(directory: dir),
                                      stateDirectory: dir)
    }
}

/// A cancelled temp reaches the phone as a zero-length rate record; unjournaled, cancelled temps would
/// stand in the phone's books.
@MainActor
final class LoanCancelRecordTests: XCTestCase {
    private let start = Date()
    private func temp(_ rate: Double, from start: Date, minutes: Double, id: String) -> LoanDoseRecord {
        LoanDoseRecord(kind: .tempBasal, startDate: start, endDate: start.addingTimeInterval(minutes * 60),
                       unitsPerHour: rate, syncIdentifier: id)
    }
    private func journaled(_ records: [LoanDoseRecord]) -> (String) -> LoanDoseRecord? {
        { id in records.first { $0.syncIdentifier == id } }
    }

    /// OmnipodKit's cancel back to the schedule: the running temp alone, shortened, under its own identity.
    func testACancelBackToTheScheduleIsJournaledAsACancel() {
        let running = temp(0.2, from: start, minutes: 30, id: "t1")
        let shortened = temp(0.2, from: start, minutes: 5, id: "t1")
        let added = PodLoanWatchController.recordsToJournal([shortened], journaled: journaled([running]))
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(added.first?.kind, .tempBasal)
        XCTAssertEqual(added.first?.startDate, shortened.endDate)
        XCTAssertEqual(added.first?.endDate, shortened.endDate)
        XCTAssertEqual(added.first?.unitsPerHour, 0)
        XCTAssertEqual(added.first?.syncIdentifier, "t1-cancel")
    }

    /// A temp change reports the old temp shortened beside the new one; the new temp ends the old, no cancel.
    func testATempChangeJournalsOnlyTheNewTemp() {
        let running = temp(0.2, from: start, minutes: 30, id: "t1")
        let shortened = temp(0.2, from: start, minutes: 5, id: "t1")
        let next = temp(0.65, from: start.addingTimeInterval(301), minutes: 30, id: "t2")
        let added = PodLoanWatchController.recordsToJournal([shortened, next], journaled: journaled([running]))
        XCTAssertEqual(added.map(\.syncIdentifier), ["t2"])
    }

    /// The running temp re-reported unchanged adds nothing, and a cancel already journaled is not journaled again.
    func testRepeatsAddNothing() {
        let running = temp(0.2, from: start, minutes: 30, id: "t1")
        XCTAssertTrue(PodLoanWatchController.recordsToJournal([running], journaled: journaled([running])).isEmpty)
        let shortened = temp(0.2, from: start, minutes: 5, id: "t1")
        let cancel = PodLoanWatchController.recordsToJournal([shortened], journaled: journaled([running]))
        XCTAssertTrue(PodLoanWatchController.recordsToJournal([shortened], journaled: journaled([running] + cancel)).isEmpty)
    }

    /// A pod that stops reports the temp it cut short beside its suspend. The suspend ends the temp: a
    /// cancel at the same instant would say the pod went back to its schedule.
    func testAPodThatStopsJournalsItsSuspendAndNoCancel() {
        let running = temp(0.2, from: start, minutes: 30, id: "t1")
        let shortened = temp(0.2, from: start, minutes: 5, id: "t1")
        let stoppedAt = start.addingTimeInterval(5 * 60)
        let suspend = LoanDoseRecord(kind: .suspend, startDate: stoppedAt, endDate: .distantFuture, unitsPerHour: 0,
                                     syncIdentifier: "s1")
        let added = PodLoanWatchController.recordsToJournal([shortened, suspend], journaled: journaled([running]))
        XCTAssertEqual(added.map(\.syncIdentifier), ["s1"])
        // The same report again, as after a failed save: still no cancel.
        XCTAssertTrue(PodLoanWatchController.recordsToJournal([shortened, suspend], journaled: journaled([running, suspend])).isEmpty)
    }

    /// A faulted pod reports a suspend, an instant: it travels open, so the phone stops the scheduled
    /// basal there; a resume ends it as a cancel does.
    func testASuspendTravelsOpenAndAResumeEndsIt() {
        let suspend = PodLoanWatchController.loanRecord(for: DoseEntry(suspendDate: start), raw: Data([0x0a]))
        XCTAssertEqual(suspend?.kind, .suspend)
        XCTAssertEqual(suspend?.startDate, start)
        XCTAssertEqual(suspend?.endDate, .distantFuture)
        XCTAssertEqual(suspend?.unitsPerHour, 0)
        XCTAssertEqual(suspend?.syncIdentifier, "0a")

        let resumeAt = start.addingTimeInterval(600)
        let resume = PodLoanWatchController.loanRecord(for: DoseEntry(resumeDate: resumeAt), raw: Data([0x0b]))
        XCTAssertEqual(resume?.kind, .tempBasal)
        XCTAssertEqual(resume?.startDate, resumeAt)
        XCTAssertEqual(resume?.endDate, resumeAt)
        XCTAssertEqual(resume?.unitsPerHour, 0)
    }
}
