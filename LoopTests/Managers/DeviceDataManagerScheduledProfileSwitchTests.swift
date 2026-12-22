//
//  DeviceDataManagerScheduledProfileSwitchTests.swift
//  LoopTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
import LoopKit
import LoopCore
@testable import Loop

@MainActor
final class RecordingAlertIssuer: AlertIssuer {
    private(set) var issued: [LoopKit.Alert] = []
    private(set) var retracted: [LoopKit.Alert.Identifier] = []

    func issueAlert(_ alert: LoopKit.Alert) async {
        issued.append(alert)
    }

    func retractAlert(identifier: LoopKit.Alert.Identifier) async {
        retracted.append(identifier)
    }

    var pending: [LoopKit.Alert] {
        issued.filter { $0.identifier.alertIdentifier == "pending" }
    }

    var failures: [LoopKit.Alert] {
        issued.filter { !["pending", "deliverySuspended"].contains($0.identifier.alertIdentifier) }
    }

    var suspended: [LoopKit.Alert] {
        issued.filter { $0.identifier.alertIdentifier == "deliverySuspended" }
    }
}

extension DeviceDataManagerTests {

    private var scheduleCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        // The schedules follow the pump's time zone.
        calendar.timeZone = pumpManager.status.timeZone
        return calendar
    }

    /// A start time two hours before the tests run, on a whole minute, so a switch made by hand is after it.
    private static let occurrenceTime = Date(timeIntervalSinceReferenceDate: (Date().timeIntervalSinceReferenceDate / 60).rounded(.down) * 60 - .hours(2))

    private var occurrence: Date {
        Self.occurrenceTime
    }

    private func start(_ profileName: String, at date: Date, id: String = UUID().uuidString, paused: Bool = false) -> ScheduledProfileSwitch {
        let components = scheduleCalendar.dateComponents([.weekday, .hour, .minute], from: date)
        return ScheduledProfileSwitch(id: id, profileName: profileName, weekday: components.weekday!, time: TimeInterval(components.hour! * 3600 + components.minute! * 60), paused: paused)
    }

    /// Default active, a stored Sport profile, `entries` saved and settled at `settledAt`.
    private func setUpSchedule(_ entries: (Date) -> [ScheduledProfileSwitch], settledAt: Date) async throws -> RecordingAlertIssuer {
        pumpManager.supportedBasalRates = (0...600).map { (Double($0) * 5).rounded() / 100 }
        settingsManager.therapySettings = TherapySettings.mockTherapySettings
        settingsManager.setScheduleTimeZone(pumpManager.status.timeZone)
        let live = settingsManager.loopSettings.liveTherapyProfile!
        var sport = live
        sport.name = "Sport"
        sport.basalRateSchedule = BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 0.5)], timeZone: live.basalRateSchedule.timeZone)!
        try await deviceDataManager.saveTherapyProfile(sport, originalName: nil)
        let issuer = RecordingAlertIssuer()
        deviceDataManager.therapyProfileAlertIssuer = issuer
        try await deviceDataManager.saveScheduledProfileSwitches(entries(occurrence), expectedFingerprint: nil)
        settingsManager.mutateLoopSettings { settings in
            settings.scheduledSwitchesSettledAt = settledAt
        }
        return issuer
    }

    private func storedSettingsCount() async throws -> Int {
        try await settingsManager.settingsStore!.getStoredSettings(start: .distantPast).count
    }

    func testDueStartSwitchesWithTheScheduledTriggerAndSettlesAtItsTime() async throws {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        let pendingBefore = issuer.pending.count

        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(3)))

        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Sport")
        XCTAssertEqual(pumpManager.basalRateSchedule?.items.map(\.value), [0.5])
        XCTAssertEqual(settingsManager.loopSettings.activeProfileSwitchTrigger, .scheduled)
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, occurrence)
        XCTAssertEqual(settingsManager.settings.activeProfileSwitchTrigger, .scheduled)
        XCTAssertTrue(issuer.failures.isEmpty)
        // The pending alert moves to the next start, a week later.
        XCTAssertEqual(issuer.retracted.last?.alertIdentifier, "pending")
        XCTAssertEqual(issuer.pending.count, pendingBefore, "The only start makes Sport active, so nothing is pending while Sport is")
    }

    func testStartWhoseProfileIsActiveIsSettledWithoutASwitch() async throws {
        _ = try await setUpSchedule({ [self.start("Default", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        let before = settingsManager.loopSettings

        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(3)))

        XCTAssertNil(pumpManager.basalRateSchedule)
        XCTAssertEqual(settingsManager.loopSettings.activeProfileName, before.activeProfileName)
        XCTAssertNil(settingsManager.loopSettings.activeProfileSwitchTrigger)
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, occurrence.addingTimeInterval(.minutes(3)))
    }

    func testManualSwitchAfterTheStartHolds() async throws {
        _ = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        try await deviceDataManager.activateTherapyProfile(named: "Sport")
        try await deviceDataManager.activateTherapyProfile(named: "Default")
        XCTAssertEqual(settingsManager.loopSettings.activeProfileSwitchTrigger, .local)
        let settledByHand = try XCTUnwrap(settingsManager.loopSettings.scheduledSwitchesSettledAt)

        await deviceDataManager.runDueScheduledProfileSwitch(now: max(settledByHand, occurrence).addingTimeInterval(.minutes(1)))

        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")
    }

    func testOnlyTheNewestOfTwoMissedStartsRuns() async throws {
        _ = try await setUpSchedule({ [self.start("Sport", at: $0.addingTimeInterval(-.hours(2))), self.start("Default", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(3)))
        try await deviceDataManager.activateTherapyProfile(named: "Sport")
        settingsManager.mutateLoopSettings { settings in
            settings.scheduledSwitchesSettledAt = self.occurrence.addingTimeInterval(-.hours(3))
        }

        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(10)))

        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, occurrence)
    }

    func testStartOlderThanTheGraceIsReportedAndNotRun() async throws {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        let now = occurrence.addingTimeInterval(.hours(25))

        await deviceDataManager.runDueScheduledProfileSwitch(now: now)

        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")
        XCTAssertNil(pumpManager.basalRateSchedule)
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, now)
        XCTAssertEqual(issuer.failures.count, 1)
        XCTAssertEqual(issuer.failures.first?.interruptionLevel, .timeSensitive)
        XCTAssertEqual(issuer.failures.first?.trigger, .immediate)
    }

    func testStartWithinTheGraceRunsLate() async throws {
        _ = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))

        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.hours(23)))

        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Sport")
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, occurrence)
    }

    func testPumpFailureIsRetriedAndArmsTheLateAlertWithTheReason() async throws {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        let settledBefore = settingsManager.loopSettings.scheduledSwitchesSettledAt
        pumpManager.basalRateScheduleSyncError = PumpManagerError.communication(nil)

        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(5)))

        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, settledBefore)
        XCTAssertTrue(issuer.failures.isEmpty)
        let pending = try XCTUnwrap(issuer.pending.last)
        XCTAssertEqual(pending.trigger, .delayed(interval: .minutes(25)))
        XCTAssertTrue(pending.backgroundContent.body.contains(TherapyProfileError.pumpSyncFailed(PumpManagerError.communication(nil).localizedDescription).localizedDescription))

        // Once delivered, a retry leaves the alert in place.
        let retractions = issuer.retracted.count
        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(35)))
        XCTAssertEqual(issuer.retracted.count, retractions)
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")

        pumpManager.basalRateScheduleSyncError = nil
        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(40)))
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Sport")
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, occurrence)
    }

    func testSuspendedPumpIsRetried() async throws {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        let status = pumpManager.status
        pumpManager.status = PumpManagerStatus(timeZone: status.timeZone, device: status.device, pumpBatteryChargeRemaining: nil,
                                               basalDeliveryState: .suspended(occurrence), bolusState: .noBolus, insulinType: status.insulinType)

        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(5)))
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")
        XCTAssertNil(pumpManager.basalRateSchedule)
        XCTAssertEqual(pumpManager.basalRateScheduleSyncCount, 0)
        XCTAssertTrue(issuer.suspended.isEmpty, "The suspension was made before the start")

        pumpManager.status = status
        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(15)))
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Sport")
    }

    func testMovingThePumpTimeZoneWestMovesTheLateAlert() async throws {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0.addingTimeInterval(.hours(26)))] }, settledAt: Date())
        await deviceDataManager.armScheduledProfileSwitchAlert()
        guard case .delayed(let before)? = issuer.pending.last?.trigger else {
            return XCTFail("The late alert is armed")
        }
        let home = pumpManager.status.timeZone
        let west = TimeZone(secondsFromGMT: home.secondsFromGMT(for: occurrence.addingTimeInterval(.hours(26))) - 3600)!

        await deviceDataManager.pumpTimeZoneDidUpdate(west, from: home)

        guard case .delayed(let after)? = issuer.pending.last?.trigger else {
            return XCTFail("The late alert is armed")
        }
        XCTAssertEqual(after, before + .hours(1), accuracy: 30)
        XCTAssertEqual(issuer.retracted.last?.alertIdentifier, "pending")

        let count = issuer.pending.count
        await deviceDataManager.pumpTimeZoneDidUpdate(west, from: west)
        XCTAssertEqual(issuer.pending.count, count)
    }

    func testImportedStartsArmTheLateAlert() async throws {
        let issuer = try await setUpSchedule({ _ in [] }, settledAt: Date())
        XCTAssertTrue(issuer.pending.isEmpty)
        let next = occurrence.addingTimeInterval(.hours(26))
        var imported = settingsManager.therapySettings
        imported.scheduledSwitches = [start("Sport", at: next)]
        settingsManager.therapySettings = imported

        await deviceDataManager.armScheduledProfileSwitchAlert()

        guard case .delayed(let interval)? = issuer.pending.last?.trigger else {
            return XCTFail("The late alert is armed")
        }
        XCTAssertEqual(interval, next.addingTimeInterval(.minutes(30)).timeIntervalSinceNow, accuracy: 30)
    }

    // MARK: - Delivery suspended by a failed write

    private static let suspendedReason = "Insulin delivery is suspended. Resume delivery in Loop."

    private func pumpStatus(_ state: PumpManagerStatus.BasalDeliveryState?, uncertain: Bool = false) -> PumpManagerStatus {
        let status = pumpManager.status
        return PumpManagerStatus(timeZone: status.timeZone, device: status.device, pumpBatteryChargeRemaining: nil,
                                 basalDeliveryState: state, bolusState: .noBolus, insulinType: status.insulinType, deliveryIsUncertain: uncertain)
    }

    /// A due switch to Sport, and a pump that fails the write and then reports `status`.
    private func setUpFailingSwitch(_ status: @escaping () -> PumpManagerStatus) async throws -> RecordingAlertIssuer {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        pumpManager.basalRateScheduleSyncError = PumpManagerError.communication(nil)
        pumpManager.statusAfterBasalRateScheduleSync = status
        return issuer
    }

    private func runSwitch(minutesLate: Double) async {
        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(minutesLate)))
    }

    func testFailedWriteThatSuspendsDeliveryAlertsAtOnceAndOnce() async throws {
        let issuer = try await setUpFailingSwitch { self.pumpStatus(.suspended(Date())) }
        let settledBefore = settingsManager.loopSettings.scheduledSwitchesSettledAt

        await runSwitch(minutesLate: 5)

        let alert = try XCTUnwrap(issuer.suspended.first)
        XCTAssertEqual(alert.trigger, .immediate)
        XCTAssertEqual(alert.interruptionLevel, .timeSensitive)
        XCTAssertTrue(alert.backgroundContent.body.contains("Sport"))
        XCTAssertTrue(alert.backgroundContent.body.contains(ScheduledProfileSwitches.localizedTime(start("Sport", at: occurrence).time)))
        XCTAssertTrue(issuer.failures.isEmpty)
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, settledBefore)
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")
        XCTAssertTrue(try XCTUnwrap(issuer.pending.last).backgroundContent.body.contains(Self.suspendedReason))

        await runSwitch(minutesLate: 10)
        await runSwitch(minutesLate: 15)
        XCTAssertEqual(issuer.suspended.count, 1)
        XCTAssertEqual(pumpManager.basalRateScheduleSyncCount, 1)
        XCTAssertFalse(issuer.retracted.contains(alert.identifier))
    }

    func testResumedDeliveryRetractsTheSuspendedAlertAndTheSwitchRuns() async throws {
        let issuer = try await setUpFailingSwitch { self.pumpStatus(.suspended(Date())) }
        await runSwitch(minutesLate: 5)

        pumpManager.status = pumpStatus(.active(Date()))
        pumpManager.basalRateScheduleSyncError = nil
        pumpManager.statusAfterBasalRateScheduleSync = nil
        await runSwitch(minutesLate: 10)

        XCTAssertEqual(issuer.retracted.filter { $0.alertIdentifier == "deliverySuspended" }.count, 1)
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Sport")
        XCTAssertNil(UserDefaults.standard.failedBasalScheduleWrite)
        XCTAssertFalse(UserDefaults.standard.scheduledProfileSwitchDeliverySuspendedAlertIssued)
    }

    func testANewSuspensionAfterARetractionAlertsAgain() async throws {
        let issuer = try await setUpFailingSwitch { self.pumpStatus(.suspended(Date())) }
        await runSwitch(minutesLate: 5)
        pumpManager.status = pumpStatus(.active(Date()))
        await runSwitch(minutesLate: 10)

        XCTAssertEqual(issuer.suspended.count, 2)
        XCTAssertEqual(pumpManager.basalRateScheduleSyncCount, 2)
    }

    func testSuspendedAlertStaysWhenResumingFails() async throws {
        var suspendedAt: Date?
        let issuer = try await setUpFailingSwitch {
            suspendedAt = suspendedAt ?? Date()
            return self.pumpStatus(.suspended(suspendedAt!))
        }
        await runSwitch(minutesLate: 5)
        XCTAssertEqual(issuer.suspended.count, 1)

        // The write waits behind a resume that fails, and delivery is still suspended since the first write.
        pumpManager.status = pumpStatus(.resuming)
        await runSwitch(minutesLate: 10)
        XCTAssertEqual(pumpManager.basalRateScheduleSyncCount, 2)
        XCTAssertFalse(issuer.retracted.contains { $0.alertIdentifier == "deliverySuspended" })
        XCTAssertTrue(UserDefaults.standard.scheduledProfileSwitchDeliverySuspendedAlertIssued)
        XCTAssertEqual(UserDefaults.standard.failedBasalScheduleWrite?.contains(try XCTUnwrap(suspendedAt)), true)
    }

    func testSuspensionFromAnUnacknowledgedWriteFoundByTheNextFailedWriteIsAlerted() async throws {
        var cancelledAt: Date?
        let issuer = try await setUpFailingSwitch {
            guard let cancelledAt else {
                cancelledAt = Date()
                return self.pumpStatus(.active(self.occurrence), uncertain: true)
            }
            return self.pumpStatus(.suspended(cancelledAt))
        }
        await runSwitch(minutesLate: 5)
        XCTAssertTrue(issuer.suspended.isEmpty)

        await runSwitch(minutesLate: 10)
        XCTAssertEqual(issuer.suspended.count, 1)
        XCTAssertEqual(pumpManager.basalRateScheduleSyncCount, 2)
    }

    func testRunWithRunningDeliveryForgetsTheFailedWrite() async throws {
        _ = try await setUpFailingSwitch { self.pumpStatus(.active(self.occurrence)) }
        await runSwitch(minutesLate: 5)
        XCTAssertNotNil(UserDefaults.standard.failedBasalScheduleWrite)

        let bolus = DoseEntry(type: .bolus, startDate: Date(), value: 1, unit: .units, automatic: false)
        let status = pumpManager.status
        pumpManager.status = PumpManagerStatus(timeZone: status.timeZone, device: status.device, pumpBatteryChargeRemaining: nil,
                                               basalDeliveryState: status.basalDeliveryState, bolusState: .inProgress(bolus), insulinType: status.insulinType)
        await runSwitch(minutesLate: 10)
        XCTAssertNil(UserDefaults.standard.failedBasalScheduleWrite)
    }

    func testSuspensionMadeAfterAFailedWriteIsNotAlerted() async throws {
        let issuer = try await setUpFailingSwitch { self.pumpStatus(.active(self.occurrence)) }
        await runSwitch(minutesLate: 5)

        pumpManager.status = pumpStatus(.suspended(Date().addingTimeInterval(1)))
        await runSwitch(minutesLate: 10)

        XCTAssertTrue(issuer.suspended.isEmpty)
        XCTAssertEqual(pumpManager.basalRateScheduleSyncCount, 1)
    }

    func testSuspensionFoundLaterFromAnUnacknowledgedWriteIsAlerted() async throws {
        var cancelledAt: Date?
        let issuer = try await setUpFailingSwitch {
            cancelledAt = cancelledAt ?? Date()
            return self.pumpStatus(.active(self.occurrence), uncertain: true)
        }
        await runSwitch(minutesLate: 5)
        // A second write fails before the first one's command is resolved.
        await runSwitch(minutesLate: 10)
        XCTAssertTrue(issuer.suspended.isEmpty)
        XCTAssertFalse(try XCTUnwrap(issuer.pending.last).backgroundContent.body.contains(Self.suspendedReason))

        pumpManager.status = pumpStatus(.suspended(try XCTUnwrap(cancelledAt)))
        await runSwitch(minutesLate: 15)

        XCTAssertEqual(issuer.suspended.count, 1)
        XCTAssertEqual(pumpManager.basalRateScheduleSyncCount, 2)
    }

    func testUncertainSuspensionIsAlertedOnceItIsCertain() async throws {
        var suspendedAt: Date?
        let issuer = try await setUpFailingSwitch {
            suspendedAt = Date()
            return self.pumpStatus(.suspended(suspendedAt!), uncertain: true)
        }
        await runSwitch(minutesLate: 5)
        XCTAssertTrue(issuer.suspended.isEmpty)
        XCTAssertFalse(try XCTUnwrap(issuer.pending.last).backgroundContent.body.contains(Self.suspendedReason))

        pumpManager.status = pumpStatus(.suspended(try XCTUnwrap(suspendedAt)))
        await runSwitch(minutesLate: 10)
        XCTAssertEqual(issuer.suspended.count, 1)
    }

    func testUncertainSuspensionThatTurnsOutToDeliverIsNotAlerted() async throws {
        let issuer = try await setUpFailingSwitch { self.pumpStatus(.suspended(Date()), uncertain: true) }
        await runSwitch(minutesLate: 5)

        pumpManager.status = pumpStatus(.active(Date()))
        pumpManager.basalRateScheduleSyncError = nil
        pumpManager.statusAfterBasalRateScheduleSync = nil
        await runSwitch(minutesLate: 10)

        XCTAssertTrue(issuer.suspended.isEmpty)
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Sport")
    }

    func testSuspensionDatedBeforeTheWriteIsNotAlerted() async throws {
        let issuer = try await setUpFailingSwitch { self.pumpStatus(.active(self.occurrence), uncertain: true) }
        let before = Date().addingTimeInterval(-1)
        await runSwitch(minutesLate: 5)

        pumpManager.status = pumpStatus(.suspended(before))
        await runSwitch(minutesLate: 10)
        XCTAssertTrue(issuer.suspended.isEmpty)
    }

    func testInoperablePumpIssuesNoSuspendedAlert() async throws {
        let issuer = try await setUpFailingSwitch { self.pumpStatus(.pumpInoperable) }
        await runSwitch(minutesLate: 5)
        XCTAssertTrue(issuer.suspended.isEmpty)
    }

    func testManualSwitchThatSuspendsDeliverySaysSo() async throws {
        let issuer = try await setUpFailingSwitch { self.pumpStatus(.suspended(Date())) }
        do {
            try await deviceDataManager.activateTherapyProfile(named: "Sport")
            XCTFail("The write fails")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(Self.suspendedReason))
        }
        do {
            try await deviceDataManager.activateTherapyProfile(named: "Sport")
            XCTFail("Delivery is suspended")
        } catch {
            XCTAssertEqual(error as? TherapyProfileError, .pumpSuspended)
        }
        XCTAssertEqual(pumpManager.basalRateScheduleSyncCount, 1)
        XCTAssertTrue(issuer.suspended.isEmpty)
    }

    func testBolusInProgressSkipsTheRunWithoutAPumpCall() async throws {
        _ = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        let status = pumpManager.status
        let bolus = DoseEntry(type: .bolus, startDate: occurrence, value: 1, unit: .units, automatic: false)
        pumpManager.status = PumpManagerStatus(timeZone: status.timeZone, device: status.device, pumpBatteryChargeRemaining: nil,
                                               basalDeliveryState: status.basalDeliveryState, bolusState: .inProgress(bolus), insulinType: status.insulinType)
        let settledBefore = settingsManager.loopSettings.scheduledSwitchesSettledAt

        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(1)))

        XCTAssertNil(pumpManager.basalRateSchedule)
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, settledBefore)
    }

    func testValidationFailureSettlesAndAlertsWithoutRetry() async throws {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        pumpManager.supportedBasalRates = [0.05, 0.1]
        let now = occurrence.addingTimeInterval(.minutes(2))

        await deviceDataManager.runDueScheduledProfileSwitch(now: now)

        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, now)
        XCTAssertEqual(issuer.failures.count, 1)
        XCTAssertTrue(issuer.failures[0].backgroundContent.body.contains(TherapyProfileError.unsupportedBasalRate(0.5).localizedDescription))
        XCTAssertNil(pumpManager.basalRateSchedule)
    }

    func testPausedStartDoesNotRunWhileAnotherStartDoes() async throws {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0, paused: true), self.start("Default", at: $0.addingTimeInterval(-.minutes(30)))] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        try await deviceDataManager.activateTherapyProfile(named: "Sport")
        settingsManager.mutateLoopSettings { settings in
            settings.scheduledSwitchesSettledAt = self.occurrence.addingTimeInterval(-.hours(1))
        }

        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(5)))

        // The paused Sport start is not newer than the Default start, which runs.
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")
        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, occurrence.addingTimeInterval(-.minutes(30)))
        XCTAssertFalse(issuer.pending.contains { $0.backgroundContent.body.contains("Sport") })
        XCTAssertTrue(issuer.failures.isEmpty)
    }

    func testResumingDoesNotCatchUpAndTheNextStartRuns() async throws {
        let paused = start("Sport", at: occurrence, id: "sport", paused: true)
        _ = try await setUpSchedule({ _ in [paused] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))

        var resumed = paused
        resumed.paused = false
        try await deviceDataManager.saveScheduledProfileSwitches([resumed], expectedFingerprint: ScheduledProfileSwitches.fingerprint([paused]))
        let resumedAt = try XCTUnwrap(settingsManager.loopSettings.scheduledSwitchesSettledAt)
        XCTAssertGreaterThan(resumedAt, occurrence)

        await deviceDataManager.runDueScheduledProfileSwitch(now: resumedAt.addingTimeInterval(.minutes(5)))
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Default")

        let next = try XCTUnwrap(ScheduledProfileSwitches.next(in: [resumed], after: resumedAt, timeZone: scheduleCalendar.timeZone))
        await deviceDataManager.runDueScheduledProfileSwitch(now: next.date.addingTimeInterval(.minutes(1)))
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Sport")
    }

    func testManualSwitchWhileStartsArePausedHolds() async throws {
        _ = try await setUpSchedule({ [self.start("Default", at: $0, paused: true)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        try await deviceDataManager.activateTherapyProfile(named: "Sport")
        let settledAt = try XCTUnwrap(settingsManager.loopSettings.scheduledSwitchesSettledAt)

        await deviceDataManager.runDueScheduledProfileSwitch(now: settledAt.addingTimeInterval(.hours(24 * 8)))

        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Sport")
    }

    func testPendingAlertIsArmedForTheNextStartOfAnotherProfile() async throws {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0), self.start("Default", at: $0.addingTimeInterval(.hours(48)))] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))

        await deviceDataManager.armScheduledProfileSwitchAlert(now: occurrence.addingTimeInterval(-.hours(1)))
        XCTAssertEqual(issuer.pending.last?.trigger, .delayed(interval: .minutes(90)))
        XCTAssertEqual(issuer.pending.last?.interruptionLevel, .timeSensitive)
        XCTAssertEqual(issuer.pending.last?.categoryIdentifier, LoopNotificationCategory.scheduledProfileSwitch.rawValue)

        await deviceDataManager.runDueScheduledProfileSwitch(now: occurrence.addingTimeInterval(.minutes(1)))
        XCTAssertEqual(deviceDataManager.activeTherapyProfileName, "Sport")
        XCTAssertEqual(issuer.pending.last?.trigger, .delayed(interval: .hours(48) + .minutes(29)))
    }

    func testSavingTheListValidatesChecksTheFingerprintAndSettles() async throws {
        _ = try await setUpSchedule({ _ in [] }, settledAt: occurrence)
        let entry = start("Sport", at: occurrence)

        do {
            try await deviceDataManager.saveScheduledProfileSwitches([entry], expectedFingerprint: "0000000000000000")
            XCTFail("Saved over a list with another fingerprint")
        } catch {
            XCTAssertEqual(error as? ScheduledProfileSwitchError, .conflict)
        }
        do {
            try await deviceDataManager.saveScheduledProfileSwitches([start("Gone", at: occurrence)], expectedFingerprint: ScheduledProfileSwitches.fingerprint([]))
            XCTFail("Saved a start of a missing profile")
        } catch {
            XCTAssertEqual(error as? TherapyProfileError, .notFound("Gone"))
        }
        XCTAssertEqual(deviceDataManager.scheduledProfileSwitches, [])

        try await deviceDataManager.saveScheduledProfileSwitches([entry], expectedFingerprint: ScheduledProfileSwitches.fingerprint([]))
        XCTAssertEqual(deviceDataManager.scheduledProfileSwitches, [entry])
        XCTAssertGreaterThan(try XCTUnwrap(settingsManager.loopSettings.scheduledSwitchesSettledAt), occurrence)
    }

    func testRenameFollowsAndDeleteRemovesScheduledSwitches() async throws {
        _ = try await setUpSchedule({ [self.start("Sport", at: $0, id: "a"), self.start("Default", at: $0.addingTimeInterval(.hours(48)), id: "b")] }, settledAt: occurrence)
        var running = try XCTUnwrap(deviceDataManager.therapyProfile(named: "Sport"))
        running.name = "Running"
        try await deviceDataManager.saveTherapyProfile(running, originalName: "Sport")
        XCTAssertEqual(deviceDataManager.scheduledProfileSwitches.map(\.profileName), ["Running", "Default"])
        XCTAssertEqual(deviceDataManager.scheduledProfileSwitches.map(\.id), ["a", "b"])

        try await deviceDataManager.deleteTherapyProfile(named: "Running")
        XCTAssertEqual(deviceDataManager.scheduledProfileSwitches.map(\.id), ["b"])
    }

    func testStartOfAMissingProfileIsReportedAndSettled() async throws {
        let issuer = try await setUpSchedule({ [self.start("Sport", at: $0)] }, settledAt: occurrence.addingTimeInterval(-.hours(1)))
        settingsManager.mutateLoopSettings { settings in
            settings.scheduledSwitches = [self.start("Gone", at: self.occurrence)]
            settings.scheduledSwitchesSettledAt = self.occurrence.addingTimeInterval(-.hours(1))
        }
        let now = occurrence.addingTimeInterval(.minutes(1))

        await deviceDataManager.runDueScheduledProfileSwitch(now: now)

        XCTAssertEqual(settingsManager.loopSettings.scheduledSwitchesSettledAt, now)
        XCTAssertTrue(issuer.failures.last?.backgroundContent.body.contains(TherapyProfileError.notFound("Gone").localizedDescription) ?? false)
    }
}
