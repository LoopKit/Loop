//
//  DeviceDataManagerTests.swift
//  LoopTests
//
//  Created by Pete Schwamb on 10/31/23.
//  Copyright © 2023 LoopKit Authors. All rights reserved.
//

import XCTest
import HealthKit
import LoopKit
import LoopKitUI
import LoopCore
@testable import Loop

@MainActor
final class DeviceDataManagerTests: XCTestCase {

    var deviceDataManager: DeviceDataManager!
    let mockDecisionStore = MockDosingDecisionStore()
    let pumpManager: MockPumpManager = MockPumpManager()
    let cgmManager: MockCGMManager = MockCGMManager()
    let trustedTimeChecker = MockTrustedTimeChecker()
    let loopControlMock = LoopControlMock()
    var settingsManager: SettingsManager!
    var uploadEventListener: MockUploadEventListener!
    // DeviceDataManager holds its AlertManager weakly.
    var alertManager: AlertManager!


    class MockAlertIssuer: AlertIssuer {
        func issueAlert(_ alert: LoopKit.Alert) {
        }

        func retractAlert(identifier: LoopKit.Alert.Identifier) {
        }
    }

    override func setUp() async throws {
        let mockUserNotificationCenter = MockUserNotificationCenter()
        let mockBluetoothProvider = MockBluetoothProvider()
        let alertPresenter = MockPresenter()

        let alertManager = AlertManager(
            alertPresenter: alertPresenter,
            userNotificationAlertScheduler: MockUserNotificationAlertScheduler(userNotificationCenter: mockUserNotificationCenter),
            alertStore: AlertStore(),
            bluetoothProvider: mockBluetoothProvider,
            analyticsServicesManager: AnalyticsServicesManager(),
            preventIssuanceBeforePlayback: false
        )
        self.alertManager = alertManager

        let persistenceController = PersistenceController.mock()

        let healthStore = HKHealthStore()

        let carbStore = CarbStore(
            cacheStore: persistenceController,
            cacheLength: .days(1)
        )

        let doseStore = await DoseStore(
            cacheStore: persistenceController
        )

        let fileManager = FileManager.default
        let documentsDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        let deviceLogDirectory = documentsDirectory.appendingPathComponent("DeviceLog")
        if !fileManager.fileExists(atPath: deviceLogDirectory.path) {
            do {
                try fileManager.createDirectory(at: deviceLogDirectory, withIntermediateDirectories: false)
            } catch let error {
                preconditionFailure("Could not create DeviceLog directory: \(error)")
            }
        }
        let deviceLog = PersistentDeviceLog(storageFile: deviceLogDirectory.appendingPathComponent("Storage.sqlite"))

        let glucoseStore = await GlucoseStore(cacheStore: persistenceController)

        let cgmEventStore = CgmEventStore(cacheStore: persistenceController)

        self.settingsManager = SettingsManager(cacheStore: persistenceController, expireAfter: .days(1), alertMuter: AlertMuter())

        self.uploadEventListener = MockUploadEventListener()

        deviceDataManager = DeviceDataManager(
            pluginManager: PluginManager(),
            deviceLog: deviceLog,
            alertManager: alertManager,
            settingsManager: settingsManager,
            healthStore: healthStore,
            carbStore: carbStore,
            doseStore: doseStore,
            glucoseStore: glucoseStore,
            cgmEventStore: cgmEventStore,
            uploadEventListener: uploadEventListener,
            crashRecoveryManager: CrashRecoveryManager(alertIssuer: MockAlertIssuer()),
            loopControl: loopControlMock,
            analyticsServicesManager: AnalyticsServicesManager(),
            activeServicesProvider: self,
            activeStatefulPluginsProvider: self,
            bluetoothProvider: mockBluetoothProvider,
            alertPresenter: alertPresenter,
            cacheStore: persistenceController,
            localCacheDuration: .days(1),
            displayGlucosePreference: DisplayGlucosePreference(displayGlucoseUnit: .milligramsPerDeciliter),
            displayGlucoseUnitBroadcaster: self
        )

        deviceDataManager.pumpManager = pumpManager
        deviceDataManager.cgmManager = cgmManager
    }

    func testEnactBolusStoresMetadataForTheDoseIdSentToThePump() async throws {
        let decisionId = UUID()
        pumpManager.enactedDoseIds = []

        try await deviceDataManager.enactBolus(units: 1, metadata: DoseMetadata(origin: .user, device: .watch, decisionId: decisionId), activationType: .manualRecommendationAccepted)

        let doseId = try XCTUnwrap(pumpManager.enactedDoseIds.first)
        let metadata = try await deviceDataManager.doseMetadataStore.metadata(for: doseId)
        XCTAssertEqual(metadata, DoseMetadata(origin: .user, device: .watch, decisionId: decisionId, activationType: .manualRecommendationAccepted))
    }

    func testAutomaticDosesStoreMetadataWithTheDecision() async throws {
        let decisionId = UUID()
        pumpManager.enactedDoseIds = []

        try await deviceDataManager.send(bolus: 0.5, tempBasal: TempBasalRecommendation(unitsPerHour: 1, duration: .minutes(30)), decisionId: decisionId, to: pumpManager)

        XCTAssertEqual(pumpManager.enactedDoseIds.count, 2)
        let metadata = try await deviceDataManager.doseMetadataStore.metadata(for: pumpManager.enactedDoseIds)
        XCTAssertEqual(metadata[pumpManager.enactedDoseIds[0]], DoseMetadata(origin: .automatic, device: .phone, decisionId: decisionId))
        XCTAssertEqual(metadata[pumpManager.enactedDoseIds[1]], DoseMetadata(origin: .automatic, device: .phone, decisionId: decisionId, activationType: .automatic))
    }

    func testDeletingThePumpManagerRecordsARemoval() async throws {
        let before = Date()
        await deviceDataManager.pumpManagerWantsDeletion(pumpManager)

        XCTAssertNil(deviceDataManager.pumpManager)
        let doses = try await deviceDataManager.doseStore.getNormalizedDoseEntries(start: before.addingTimeInterval(-.minutes(5)))
        let suspend = try XCTUnwrap(doses.first { $0.type == .suspend })
        XCTAssertGreaterThanOrEqual(suspend.startDate, before)
        XCTAssertEqual(suspend.endDate.timeIntervalSince(suspend.startDate), .hours(1), accuracy: 1)
    }

    private func delayedAlert(from managerIdentifier: String, _ alertIdentifier: String) -> LoopKit.Alert {
        let content = LoopKit.Alert.Content(title: "title", body: "body", acknowledgeActionButtonLabel: "OK")
        return LoopKit.Alert(identifier: LoopKit.Alert.Identifier(managerIdentifier: managerIdentifier, alertIdentifier: alertIdentifier),
                             foregroundContent: content, backgroundContent: content, trigger: .delayed(interval: .hours(1)))
    }

    func testDeletingThePumpManagerRetractsItsAlerts() async throws {
        let pumpIdentifier = pumpManager.pluginIdentifier
        let cgmIdentifier = cgmManager.pluginIdentifier
        await alertManager.issueAlert(delayedAlert(from: pumpIdentifier, "suspendReminder"))
        await alertManager.issueAlert(delayedAlert(from: cgmIdentifier, "sensorReminder"))

        await deviceDataManager.pumpManagerWantsDeletion(pumpManager)

        let pumpAlerts = try await alertManager.alertStore.lookupAllUnretracted(managerIdentifier: pumpIdentifier)
        XCTAssertTrue(pumpAlerts.isEmpty)
        let cgmAlerts = try await alertManager.alertStore.lookupAllUnretracted(managerIdentifier: cgmIdentifier)
        XCTAssertEqual(cgmAlerts.map(\.alertIdentifier), ["sensorReminder"])
    }

    func testDeletingThePumpManagerRetractsAnAlertIssuedTwice() async throws {
        let pumpIdentifier = pumpManager.pluginIdentifier
        await alertManager.issueAlert(delayedAlert(from: pumpIdentifier, "suspendReminder"))
        await alertManager.issueAlert(delayedAlert(from: pumpIdentifier, "suspendReminder"))
        let issued = try await alertManager.alertStore.lookupAllUnretracted(managerIdentifier: pumpIdentifier)
        XCTAssertEqual(issued.count, 2)

        await deviceDataManager.pumpManagerWantsDeletion(pumpManager)

        let remaining = try await alertManager.alertStore.lookupAllUnretracted(managerIdentifier: pumpIdentifier)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testDeletingTheCGMManagerRetractsItsAlerts() async throws {
        let pumpIdentifier = pumpManager.pluginIdentifier
        let cgmIdentifier = cgmManager.pluginIdentifier
        await alertManager.issueAlert(delayedAlert(from: pumpIdentifier, "suspendReminder"))
        await alertManager.issueAlert(delayedAlert(from: cgmIdentifier, "sensorReminder"))

        await deviceDataManager.cgmManagerWantsDeletion(cgmManager)

        let cgmAlerts = try await alertManager.alertStore.lookupAllUnretracted(managerIdentifier: cgmIdentifier)
        XCTAssertTrue(cgmAlerts.isEmpty)
        let pumpAlerts = try await alertManager.alertStore.lookupAllUnretracted(managerIdentifier: pumpIdentifier)
        XCTAssertEqual(pumpAlerts.map(\.alertIdentifier), ["suspendReminder"])
    }

    func testARemovedPumpDoesNotReplaceTheSavedPump() async throws {
        await deviceDataManager.pumpManagerWantsDeletion(pumpManager)
        XCTAssertNil(deviceDataManager.rawPumpManager)

        // A sync the removed pump started before its removal finishes after it.
        await deviceDataManager.pumpManagerDidUpdateState(pumpManager)

        XCTAssertNil(deviceDataManager.rawPumpManager)
    }

    func testARemovedPumpDoesNotAddToTheDoseRecords() async throws {
        let before = Date()
        await deviceDataManager.pumpManagerWantsDeletion(pumpManager)
        let newPump = MockPumpManager()
        deviceDataManager.pumpManager = newPump

        let dose = DoseEntry(type: .bolus, startDate: before, endDate: before.addingTimeInterval(40), value: 1, unit: .units)
        let bolus = NewPumpEvent(date: before, dose: dose, raw: Data("removed pump bolus".utf8), title: "Bolus", type: .bolus)
        do {
            try await deviceDataManager.pumpManager(pumpManager, hasNewPumpEvents: [bolus], lastReconciliation: Date(), replacePendingEvents: false)
            XCTFail("A removed pump's events were accepted")
        } catch is RemovedDeviceManagerError {
        }
        do {
            _ = try await deviceDataManager.pumpManager(pumpManager, didReadReservoirValue: 62.9, at: Date())
            XCTFail("A removed pump's reservoir reading was accepted")
        } catch is RemovedDeviceManagerError {
        }

        let events = try await deviceDataManager.doseStore.getPumpEventValues(since: before.addingTimeInterval(-1))
        XCTAssertFalse(events.contains { $0.dose?.type == .bolus })
        let reservoirValues = try await deviceDataManager.doseStore.getReservoirValues(since: before.addingTimeInterval(-1))
        XCTAssertTrue(reservoirValues.isEmpty)
    }

    func testARemovedPumpCannotRemoveItsReplacement() async throws {
        await deviceDataManager.pumpManagerWantsDeletion(pumpManager)
        let newPump = MockPumpManager()
        deviceDataManager.pumpManager = newPump

        await deviceDataManager.pumpManagerWantsDeletion(pumpManager)

        XCTAssertTrue(deviceDataManager.pumpManager === newPump)
    }

    func testARemovedCGMDoesNotReplaceTheSavedCGM() async throws {
        await deviceDataManager.cgmManagerWantsDeletion(cgmManager)
        XCTAssertNil(deviceDataManager.rawCGMManager)

        await deviceDataManager.cgmManagerDidUpdateState(cgmManager)

        XCTAssertNil(deviceDataManager.rawCGMManager)
    }

    func testARemovedCGMCannotRemoveItsReplacement() async throws {
        await deviceDataManager.cgmManagerWantsDeletion(cgmManager)
        let newCGM = MockCGMManager()
        deviceDataManager.cgmManager = newCGM

        await deviceDataManager.cgmManagerWantsDeletion(cgmManager)

        XCTAssertTrue(deviceDataManager.cgmManager === newCGM)
    }

    func testValidateMaxTempBasalDoesntCancelTempBasalIfHigher() async throws {
        let dose = DoseEntry(
            type: .tempBasal,
            startDate: Date(),
            value: 3.0,
            unit: .unitsPerHour,
            doseId: nil,
            automatic: true
        )
        pumpManager.status.basalDeliveryState = .tempBasal(dose)

        let newLimits = DeliveryLimits(
            maximumBasalRate: LoopQuantity(unit: .internationalUnitsPerHour, doubleValue: 5),
            maximumBolus: nil
        )
        let limits = try await deviceDataManager.syncDeliveryLimits(deliveryLimits: newLimits)

        XCTAssertNil(loopControlMock.lastCancelActiveTempBasalReason)
        XCTAssertTrue(mockDecisionStore.dosingDecisions.isEmpty)
        XCTAssertEqual(limits.maximumBasalRate, newLimits.maximumBasalRate)
    }

    func testValidateMaxTempBasalCancelsTempBasalIfLower() async throws {
        let dose = DoseEntry(
            type: .tempBasal,
            startDate: Date(),
            endDate: nil,
            value: 5.0,
            unit: .unitsPerHour,
            doseId: nil
        )
        pumpManager.status.basalDeliveryState = .tempBasal(dose)

        let newLimits = DeliveryLimits(
            maximumBasalRate: LoopQuantity(unit: .internationalUnitsPerHour, doubleValue: 3),
            maximumBolus: nil
        )
        let limits = try await deviceDataManager.syncDeliveryLimits(deliveryLimits: newLimits)

        XCTAssertEqual(.maximumBasalRateChanged, loopControlMock.lastCancelActiveTempBasalReason)
        XCTAssertEqual(limits.maximumBasalRate, newLimits.maximumBasalRate)
    }

    func testReceivedUnreliableCGMReadingCancelsTempBasal() {
        let dose = DoseEntry(
            type: .tempBasal,
            startDate: Date(),
            value: 5.0,
            unit: .unitsPerHour,
            doseId: nil
        )
        pumpManager.status.basalDeliveryState = .tempBasal(dose)

        settingsManager.mutateLoopSettings { settings in
            settings.basalRateSchedule = BasalRateSchedule(dailyItems: [RepeatingScheduleValue(startTime: 0, value: 3.0)])
        }

        loopControlMock.cancelExpectation = expectation(description: "Temp basal cancel")

        if let deviceManager = self.deviceDataManager {
            Task.detached {
                await deviceManager.cgmManager(self.cgmManager, hasNew: .unreliableData)
            }
        }

        wait(for: [loopControlMock.cancelExpectation!], timeout: 1)

        XCTAssertEqual(loopControlMock.lastCancelActiveTempBasalReason, .unreliableCGMData)
    }

    func testUploadEventListener() {
        let alertStore = AlertStore()
        deviceDataManager.alertStoreHasUpdatedAlertData(alertStore)
        XCTAssertEqual(uploadEventListener.lastUploadTriggeringType, .alert)
    }

}

extension DeviceDataManagerTests: ActiveServicesProvider {
    nonisolated var activeServices: [LoopKit.Service] {
        return []
    }
    

}

extension DeviceDataManagerTests: ActiveStatefulPluginsProvider {
    nonisolated var activeStatefulPlugins: [LoopKit.StatefulPluggable] {
        return []
    }
}

extension DeviceDataManagerTests: DisplayGlucoseUnitBroadcaster {
    func addDisplayGlucoseUnitObserver(_ observer: LoopKitUI.DisplayGlucoseUnitObserver) {
    }
    
    func removeDisplayGlucoseUnitObserver(_ observer: LoopKitUI.DisplayGlucoseUnitObserver) {
    }
    
    func notifyObserversOfDisplayGlucoseUnitChange(to displayGlucoseUnit: LoopUnit) {
    }
}
