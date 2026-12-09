//
//  PodLoanWatchController+Delegates.swift
//  WatchApp Extension
//
//  The controller as the pod's host during a loan: PumpManagerDelegate, status observer and
//  DeviceManagerDelegate. The pump-event report writes the book, then the journal.
//

import Foundation
import HealthKit
import LoopKit
import LoopCore
import WatchKit
import os.log

extension PodLoanWatchController: PumpManagerDelegate {
    /// A driver released by a teardown can still report, when the release let its last command finish:
    /// the controller stays its delegate (the driver treats none as impossible) and drops what it says.
    func isCurrentDriver(_ manager: PumpManager) -> Bool {
        (manager as AnyObject) === (pumpManager as AnyObject?)
    }

    /// Saved on every update; its presence tells the next launch the loan was live.
    func pumpManagerDidUpdateState(_ pumpManager: PumpManager) async {
        // The pod's handle is saved after the loan too: a release can still drop one that never connected.
        savePumpLocalState(of: pumpManager)
        guard isCurrentDriver(pumpManager) else { return }
        pumpStateStore.wrappedValue = pumpManager.watchRawValue
        reportPumpFaultOnce()
        considerOtherController()
        considerPodGone()
    }

    /// The pump manager's report of the pod for the phone's to take on (`syncDeviceState`): sent with
    /// records, status reports and hand-back offers while this watch holds the pod. Facts only: the
    /// kit leaves the pod's keys out.
    func pumpStateReport() -> Data? {
        guard phase == .active, let report = (pumpManager as? ExclusiveDeviceControl)?.exportStateReport() else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: report.rawValue, format: .binary, options: 0)
    }

    /// This watch took a pod over and its pump manager now says it has none.
    var pumpHasNoPod: Bool {
        deliveredAtTakeover != nil && pumpControl?.hasDevice == false
    }

    /// The pump manager lost its pod during the loan: the looper deactivated the faulted pod from its
    /// alert. Nothing is left to loop, so Sport Mode ends (rows 26 and 27). Once per loan.
    func considerPodGone() {
        DispatchQueue.main.async {
            guard self.phase == .active, !self.podDeactivatedHere, self.pumpHasNoPod else { return }
            self.podWasDeactivated()
        }
    }

    /// The phone hears of a fault once per loan, without waiting to be asked.
    func reportPumpFaultOnce() {
        guard pumpFaultDescription != nil, phase == .active, let current = epoch, faultReportedEpoch != current else { return }
        faultReportedEpoch = current
        sendHoldsPodStatusReport(reason: "the pod faulted")
    }

    /// Book, close the ledger's window, return, then journal. On a failed write nothing is acked or
    /// journaled; the pod re-reports. An empty report still advances the recency gate. The window
    /// closes before the return, so the cycle this report feeds sees anything it books.
    func pumpManager(_ pumpManager: PumpManager, hasNewPumpEvents events: [NewPumpEvent], lastReconciliation: Date?, replacePendingEvents: Bool) async throws {
        guard isCurrentDriver(pumpManager) else {
            SportLog.event("loan", "ignored \(events.count) pump event(s) from a released pod driver")
            return
        }
        let odometer = pumpManager as? PumpDeliveryOdometer
        let reading = odometer?.deliveredUnits
        let insulinType = pumpManager.status.insulinType
        do {
            try await loopManager.recordPumpEvents(events, lastReconciliation: lastReconciliation, replacePendingEvents: replacePendingEvents)
            if let odometer, let reading {
                await checkOwnPumpTotal(reading: reading, pulseUnits: odometer.deliveryPulseUnits, insulinType: insulinType)
            }
        } catch {
            SportLog.event("book", "could not store \(events.count) pump event(s); the pod reports them again: \(String(describing: error))")
            throw error
        }
        let doseMetadata = await loopManager.doseMetadata(for: events.compactMap { $0.dose?.doseId })
        DispatchQueue.main.async { self.journalPumpEvents(events, doseMetadata: doseMetadata) }
    }

    /// No reservoir history on the wrist; declared not continuous.
    func pumpManager(_ pumpManager: PumpManager, didReadReservoirValue units: Double, at date: Date) async throws -> (newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool) {
        struct SimpleReservoirValue: ReservoirValue {
            let startDate: Date
            let unitVolume: Double
        }
        return (newValue: SimpleReservoirValue(startDate: date, unitVolume: units), lastValue: nil, areStoredValuesContinuous: false)
    }

    /// The loan-seeded dose store sets the boundary, as on the phone.
    func startDateToFilterNewPumpEvents(for manager: PumpManager) async -> Date {
        return loopManager.doseStore.pumpEventQueryAfterDate
    }

    /// Cycles run on CGM readings, not the pod's heartbeat.
    func pumpManagerBLEHeartbeatDidFire(_ pumpManager: PumpManager) async {
    }

    /// Runtime comes from the sensor's and the pod's own Bluetooth wakes.
    func pumpManagerMustProvideBLEHeartbeat(_ pumpManager: PumpManager) async -> Bool {
        return false
    }

    func pumpManager(_ pumpManager: PumpManager, didError error: PumpManagerError) async {
        log.error("PumpManager error: %{public}@", String(describing: error))
    }

    func pumpManager(_ pumpManager: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents pumpRecordsBasalProfileStartEvents: Bool) async {
        loopManager.doseStore.pumpRecordsBasalProfileStartEvents = pumpRecordsBasalProfileStartEvents
    }

    func pumpManager(_ pumpManager: PumpManager, didAdjustPumpClockBy adjustment: TimeInterval) async {
        log.default("Pump clock adjusted by %f", adjustment)
    }

    /// Refused: the schedule is frozen to the grant, and the phone's audit uses the same one.
    func pumpManager(_ pumpManager: PumpManager, didRequestBasalRateScheduleChange basalRateSchedule: BasalRateSchedule) async throws {
        // Basal schedule changes are the phone's; the closest stock error.
        throw LoopError.configurationError(.basalRateSchedule)
    }

    /// The phone owns the pump's lifecycle: the loan's pump manager is not removed on request here.
    func pumpManagerWantsDeletion(_ pumpManager: PumpManager) async {
        log.default("PumpManager wants deletion")
    }

    func pumpManagerPumpWasReplaced(_ pumpManager: PumpManager) async {
        log.default("Pump was replaced")
    }

    /// No trusted second clock on the wrist.
    var detectedSystemTimeOffset: TimeInterval {
        return 0
    }

    /// Stock returns `dosingEnabled`; here, the wrist's loop switch during a live loan. A watch
    /// mid-takeover or mid-drain is not dosing automatically.
    var automaticDosingEnabled: Bool {
        return phase == .active && loopManager.closedLoopEnabled
    }

    /// Judged against the override-applied schedule. Simpler than stock's: only MockKit's phone UI
    /// reads this, and nothing reads it on the watch.
    var automatedTreatmentState: AutomatedTreatmentState? {
        guard phase == .active else { return nil }
        guard let dose = loopManager.pumpManager?.status.basalDeliveryState?.currentTempBasal else { return .neutralNoOverride }
        let scheduled = loopManager.basalRateScheduleApplyingOverrideHistory?.value(at: now()) ?? 0
        if dose.unitsPerHour == 0 { return .minimumDelivery }
        if dose.unitsPerHour > scheduled { return .increasedInsulin }
        if dose.unitsPerHour < scheduled { return .decreasedInsulin }
        return .neutralNoOverride
    }
}

extension PodLoanWatchController {
    /// A loan is running: its pump manager is here, or will be once a relaunch has rebuilt it.
    func isLoanRunning() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume(returning: self.phase == .active) }
        }
    }

    /// The loaned pump, for an alert it raised, while the loan is live.
    func pumpAlertResponder(for managerIdentifier: String) async -> AlertResponder? {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                let pump = self.phase == .active ? self.pumpManager : nil
                continuation.resume(returning: pump?.pluginIdentifier == managerIdentifier ? pump : nil)
            }
        }
    }
}

extension PodLoanWatchController: PumpManagerStatusObserver {
    func pumpManager(_ pumpManager: PumpManager, didUpdate status: PumpManagerStatus, oldStatus: PumpManagerStatus) {
        guard isCurrentDriver(pumpManager) else { return }
        log.default("Pump status: %{public}@", String(describing: status.basalDeliveryState))
        // As stock `DeviceDataManager.pumpManager(_:didUpdate:oldStatus:)`.
        loopManager.doseStore.device = status.device
        loopManager.bolusStateDidChange(to: status.bolusState, from: oldStatus.bolusState, pumpManager: pumpManager)
        // An End waiting for the bolus: the pod taking it, or its end, is the moment to look again.
        if endWaitingForBolus != nil, status.bolusState != oldStatus.bolusState {
            DispatchQueue.main.async { self.checkEndWaitingForBolus() }
        }
    }
}

extension PodLoanWatchController: DeviceManagerDelegate {
    /// Forwards the manager: this delegate serves both the CGM and the pump.
    func deviceManager(_ manager: DeviceManager, logEventForDeviceIdentifier deviceIdentifier: String?, type: DeviceLogEntryType, message: String, completion: ((Error?) -> Void)?) {
        loopManager.deviceManager(manager, logEventForDeviceIdentifier: deviceIdentifier, type: type, message: message, completion: completion)
    }

    func issueAlert(_ alert: LoopKit.Alert) {
        loopManager.issueAlert(alert)
    }

    func retractAlert(identifier: LoopKit.Alert.Identifier) {
        loopManager.retractAlert(identifier: identifier)
    }

    func doesIssuedAlertExist(identifier: LoopKit.Alert.Identifier) async throws -> Bool {
        try await loopManager.doesIssuedAlertExist(identifier: identifier)
    }

    func lookupAllUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] {
        try await loopManager.lookupAllUnretracted(managerIdentifier: managerIdentifier)
    }

    func lookupAllUnacknowledgedUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] {
        try await loopManager.lookupAllUnacknowledgedUnretracted(managerIdentifier: managerIdentifier)
    }

    func recordRetractedAlert(_ alert: LoopKit.Alert, at date: Date) {
        loopManager.recordRetractedAlert(alert, at: date)
    }

    /// The pump's link is up and it has answered.
    func deviceManagerControlDidBecomeReady(_ manager: DeviceManager) async {
        guard (manager as AnyObject) === (pumpManager as AnyObject?) else { return }
        pumpControlDidBecomeReady()
    }
}

extension LoanGrant {
    /// A dormant grant is issued expired; a seize re-stamps the epoch and lease. Everything else is the
    /// stored grant as the phone sent it: a copy, so a field added to the grant is never left behind.
    func withEpoch(_ newEpoch: Int, leaseUntil: Date) -> LoanGrant {
        var grant = self
        grant.epoch = newEpoch
        grant.expiresAt = leaseUntil
        return grant
    }
}
